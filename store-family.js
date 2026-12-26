// 品物の追加・買えた・直す・消すと、家族共有（合言葉で参加した端末どうしの同期）。
// 自分用の品物は store-local.js（端末の中だけ）、「家族」に追加した品物（it.fam）はサーバーに置く。
// index.html 側の items / removingIds / justAddedId / render / showToast などを使う。
const FAMILY_KEY = 'shopping_family';
const FAMILY_ON = !!(window.APP_CONFIG && APP_CONFIG.supabaseUrl && APP_CONFIG.supabaseKey);
const FAMILY_ERRORS = {
  notfound: 'この合言葉は見つかりません。送ってくれた人に確かめてください',
  taken: 'この合言葉はもう使われています。別の言葉にしてください',
  pass: '合言葉は4文字以上、40文字までで決めてください',
  name: '名前を入れてください',
  wait: '間違いが続いたので、15分ほど待ってからもう一度試してください',
  full: '今はこれ以上増やせません',
  token: '家族の共有が切れています。もう一度参加してください',
  ready: '家族共有は、まだ準備中です',
  net: '通信できませんでした。電波を確かめてもう一度試してください'
};

// 参加中なら { token, pass, members, items }。items は最後に見た家族の品物（電波がないとき用の控え）
let fam = readFamily();
let pendingOps = 0;  // 通信中の変更の数
let famEpoch = 0;    // 変更の開始・終了ごとに進める。途中で動いたら、取り直した一覧は古いとみなす

function readFamily(){
  if(!FAMILY_ON) return null;
  try{
    const f = JSON.parse(localStorage.getItem(FAMILY_KEY) || 'null');
    return f && f.token && Array.isArray(f.items) && Array.isArray(f.members) ? f : null;
  }catch(e){ return null; }
}
function saveFamily(){
  try{
    if(fam) localStorage.setItem(FAMILY_KEY, JSON.stringify(fam));
    else localStorage.removeItem(FAMILY_KEY);
    chloeSoon();
    return true;
  }catch(e){ console.error('saveFamily failed', e); return false; }
}

// サーバーの関数を呼ぶ。失敗は { error: 種類 } で返し、例外は投げない
// leaving：画面を閉じるときも最後まで送る
function familyCall(name, args){ return rpcCall('family_' + name, args); }
async function rpcCall(name, args, leaving){
  const ctl = new AbortController();
  const timer = setTimeout(()=> ctl.abort(), 15000);
  try{
    const res = await fetch(APP_CONFIG.supabaseUrl + '/rest/v1/rpc/' + name, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', apikey: APP_CONFIG.supabaseKey },
      body: JSON.stringify(args),
      signal: ctl.signal,
      keepalive: !!leaving
    });
    if(res.status === 404) return { error: 'ready' };
    if(!res.ok) return { error: 'net' };
    return (await res.json()) || { error: 'net' };
  }catch(e){
    return { error: 'net' };
  }finally{
    clearTimeout(timer);
  }
}
// 参加中の品物を変える通信。終わったら最新の一覧に合わせる
async function familyOp(name, args, minMs){
  const token = fam.token;
  pendingOps++; famEpoch++;
  const [r] = await Promise.all([
    familyCall(name, Object.assign({ p_token: token }, args)),
    new Promise(resolve => setTimeout(resolve, minMs || 0))
  ]);
  pendingOps--; famEpoch++;
  if(r.error === 'token') familyLost(token);
  else if(pendingOps === 0) setTimeout(syncFamily, 0);
  return r;
}
function familyLost(token){
  if(!fam || fam.token !== token) return;
  fam = null;
  saveFamily();
  refreshItems();
  showToast(FAMILY_ERRORS.token);
}

// 自分用と家族の品物を、1つのリスト（新しい順）にまとめる
function loadItems(){
  const mine = fam ? fam.items.map(i => Object.assign({}, i, { fam: true })) : [];
  const ids = new Set(mine.map(i => i.id));
  const list = mine.concat(readAll().filter(i => !i.checked && !ids.has(i.id)));
  const have = new Set(list.map(i => i.id));
  items.forEach(i => { if(removingIds.has(i.id) && !have.has(i.id)) list.push(i); }); // 買えたの動きの途中
  return list.sort((a, b) => new Date(b.created_at) - new Date(a.created_at));
}
// 変わっていなければ描き直さない（開いているカテゴリの選択などを閉じないため）
function refreshItems(force){
  const next = loadItems();
  if(!force && JSON.stringify(next) === JSON.stringify(items) && !!fam === refreshItems.joined) return;
  refreshItems.joined = !!fam;
  items = next;
  render();
}

function newId(){
  if(crypto.randomUUID) return crypto.randomUUID();
  const b = crypto.getRandomValues(new Uint8Array(16));
  b[6] = b[6] & 15 | 64; b[8] = b[8] & 63 | 128;
  const h = Array.from(b, x => x.toString(16).padStart(2, '0')).join('');
  return h.replace(/^(.{8})(.{4})(.{4})(.{4})/, '$1-$2-$3-$4-');
}

// 追加した品物は、まず自分用になる。保存できたら true（失敗時は呼び出し側で入力内容を戻す）
async function addItem(name, category){
  name = name.trim();
  if(!name) return true;
  const it = { id: newId(), name, category: category || '食品', checked: false, created_at: new Date().toISOString() };
  if(!localPut(it)) return false;
  if(activeCategory === '家族') activeCategory = 'すべて';
  justAddedId = it.id;
  refreshItems(true);
  return true;
}

function putFamilyItem(it){
  if(!fam) return;
  fam.items = [{ id: it.id, name: it.name, category: it.category, created_at: it.created_at }].concat(fam.items.filter(i => i.id !== it.id));
  saveFamily();
}
function dropFamilyItem(id){
  if(!fam) return;
  fam.items = fam.items.filter(i => i.id !== id);
  saveFamily();
}

// 家族の品物をサーバーから消した結果（「元に戻す」が、消し終わるのを待つため）
const removals = new Map();
function removeFamilyItem(id, minMs){
  const p = familyOp('remove', { p_id: id }, minMs).then(r => {
    if(!r.error) dropFamilyItem(id);
    else if(r.error !== 'token'){
      if(undoItem && undoItem.id === id) hideUndo();
      showToast('通信できなかったので、リストに戻しました');
    }
    return !r.error;
  });
  removals.set(id, p);
  return p;
}

async function completeItem(id){
  if(removingIds.has(id)) return;
  const it = items.find(i => i.id === id);
  if(!it) return;
  removingIds.add(id);
  render();
  if(it.fam){
    await removeFamilyItem(id, 500);
  } else {
    localPatch(id, { checked: true });
    await new Promise(resolve => setTimeout(resolve, 500));
    localRemove(id);
  }
  removingIds.delete(id);
  refreshItems(true);
}

async function deleteItem(id){
  const it = items.find(i => i.id === id);
  if(!it) return;
  items = items.filter(i => i.id !== id);
  render();
  if(it.fam) await removeFamilyItem(id);
  else localRemove(id);
  refreshItems();
}

// 「元に戻す」。家族の品物は家族に戻す
async function restoreItem(it){
  const gone = removals.get(it.id);
  if(gone && !(await gone)) return; // 消せていなかったので、リストに残っている
  removals.delete(it.id);
  const back = { id: newId(), name: it.name, category: it.category, checked: false, created_at: it.created_at };
  // 先に端末に入れてから家族へ送る。送れなくても品物はなくならない
  if(!localPut(back)) return;
  justAddedId = back.id;
  refreshItems(true);
  if(it.fam && fam && !(await shareItem(back.id))) showToast('通信できなかったので、自分用として戻しました');
}

async function changeCategory(id, category){
  const it = items.find(i => i.id === id);
  if(!it || it.category === category) return;
  it.category = category;
  render();
  const catEl = listEl.querySelector(`li[data-id="${id}"] .item-cat`);
  if(catEl){
    catEl.classList.add('cat-pulse');
    catEl.addEventListener('animationend', ()=> catEl.classList.remove('cat-pulse'), { once:true });
  }
  await saveChange(it, { category });
}
async function renameItem(id, name){
  const it = items.find(i => i.id === id);
  if(!it || !name || it.name === name) return;
  it.name = name;
  render();
  await saveChange(it, { name });
}
async function saveChange(it, patch){
  if(!it.fam){ localPatch(it.id, patch); return; }
  const r = await familyOp('edit', { p_id: it.id, p_name: patch.name || null, p_category: patch.category || null });
  if(r.error){
    if(r.error !== 'token') showToast('直せませんでした。電波を確かめてもう一度試してください');
  } else if(fam){
    fam.items = fam.items.map(i => i.id === it.id ? Object.assign({}, i, patch) : i);
    saveFamily();
    if(!r.found) showToast('この品物は、ほかの人がもう消していました');
  }
  refreshItems();
}

// 自分用 → 家族。サーバーに保存できてから、端末側を消す
async function shareItem(id){
  const it = readAll().find(i => i.id === id);
  if(!it || !fam) return false;
  const r = await familyOp('add', { p_id: it.id, p_name: it.name, p_category: it.category, p_created_at: it.created_at });
  if(r.error){
    if(r.error === 'full') showToast('家族の品物がいっぱいです。買えた物を消してから試してください');
    return false;
  }
  // 通信中に名前などを直していたら、直した内容で続ける
  const now = readAll().find(i => i.id === id);
  putFamilyItem(now || it);
  localRemove(id);
  refreshItems();
  if(now && (now.name !== it.name || now.category !== it.category)) familyOp('edit', { p_id: id, p_name: now.name, p_category: now.category });
  return true;
}
// 家族 → 自分用。端末に保存できてから、サーバー側を消す
async function unshareItem(id){
  const it = fam && fam.items.find(i => i.id === id);
  if(!it) return false;
  // moving：サーバーから消し終わるまでの印。syncFamily が端末側を消さないようにする
  if(!localPut(Object.assign({ checked: false, moving: Date.now() }, it))) return false;
  const r = await familyOp('remove', { p_id: id });
  if(r.error && r.error !== 'token'){
    // 消えたか分からないので、端末側も残しておく。次に一覧を取れたときに syncFamily が片方にする
    localPatch(id, { moving: 0 });
    return false;
  }
  localPatch(id, { moving: undefined });
  dropFamilyItem(id);
  refreshItems();
  return true;
}

// サーバーの一覧に合わせる
let syncing = false;
async function syncFamily(){
  if(!fam || syncing || pendingOps > 0) return;
  syncing = true;
  const token = fam.token, epoch = famEpoch;
  const r = await familyCall('list', { p_token: token });
  syncing = false;
  if(r.error === 'token'){ familyLost(token); return; }
  if(r.error || !fam || fam.token !== token) return;
  if(epoch !== famEpoch || pendingOps > 0){
    if(pendingOps === 0) setTimeout(syncFamily, 0);
    return;
  }
  fam.items = r.items;
  fam.members = r.members;
  saveFamily();
  // 通信が切れて両方に残った品物は、家族のほうだけにする
  const ids = new Set(r.items.map(i => i.id));
  const all = readAll();
  const rest = all.filter(i => !(ids.has(i.id) && !(i.moving && Date.now() - i.moving < 60000)));
  if(rest.length !== all.length) writeAll(rest);
  refreshItems();
  familyChanged();
}

// 合言葉を決めて始める（create）／合言葉で参加する（join）。うまくいったら ''、だめなら理由の文を返す
async function enterFamily(how, pass, name){
  const r = await familyCall(how, { p_pass: pass, p_name: name });
  if(r.error) return FAMILY_ERRORS[r.error] || FAMILY_ERRORS.net;
  fam = { token: r.token, pass: pass.trim(), members: r.members, items: r.items };
  const ok = saveFamily();
  refreshItems();
  return ok ? '' : 'この端末に保存できませんでした。閉じると、もう一度参加が必要になります';
}
async function leaveFamily(){
  const r = await familyCall('leave', { p_token: fam.token });
  if(r.error) return FAMILY_ERRORS[r.error] || FAMILY_ERRORS.net;
  fam = null;
  saveFamily();
  refreshItems();
  return '';
}

// ===== 以前の保存先（サーバー）から、自分用として端末に移す =====
async function oldRows(){
  if(!FAMILY_ON || !APP_CONFIG.oldTable || location.hostname !== APP_CONFIG.oldHost) return [];
  try{
    const res = await fetch(APP_CONFIG.supabaseUrl + '/rest/v1/' + APP_CONFIG.oldTable + '?select=id,name,category,created_at&checked=eq.false', { headers: { apikey: APP_CONFIG.supabaseKey } });
    const rows = res.ok ? await res.json() : [];
    return Array.isArray(rows) ? rows : [];
  }catch(e){ return []; }
}
function importRows(rows){
  const all = readAll();
  const have = new Set(all.map(i => i.id));
  const add = rows.filter(r => !have.has(r.id)).map(r => ({ id: r.id, name: r.name, category: r.category, checked: false, created_at: r.created_at }));
  if(!writeAll(all.concat(add))) return false;
  const saved = new Set(readAll().map(i => i.id));
  refreshItems();
  return rows.every(r => saved.has(r.id));
}

// 古い端末で付いた番号だけの id は、サーバーに送れる形に直しておく
function fixOldIds(){
  const ok = /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i;
  const all = readAll();
  if(all.some(i => !ok.test(i.id))) writeAll(all.map(i => ok.test(i.id) ? i : Object.assign({}, i, { id: newId() })));
}

// 起動後に呼ぶ。開いたとき・戻ってきたとき・開いている間は約25秒ごとに合わせる
function startSync(){
  const now = ()=>{ if(document.visibilityState === 'visible') syncFamily(); };
  now();
  setInterval(now, 25000);
  document.addEventListener('visibilitychange', now);
  window.addEventListener('focus', now);
  window.addEventListener('online', now);
  window.addEventListener('pageshow', (e)=>{ if(e.persisted) now(); });
  // 同じ端末で2つ開いているとき、もう片方の変更を反映する
  window.addEventListener('storage', (e)=>{
    if(e.key === FAMILY_KEY){ fam = readFamily(); famEpoch++; }
    if(e.key === FAMILY_KEY || e.key === STORAGE_KEY){ refreshItems(); familyChanged(); }
  });
}
