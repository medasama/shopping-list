// 自分用の品物の保存処理（この端末の中だけ。外部には送らない）。
// 画面から呼ぶ処理（追加・買えた・消すなど）は store-family.js にあり、自分用の品物のときにここを使う。
const STORAGE_KEY = 'shopping_items';

function readAll(){
  try{
    const a = JSON.parse(localStorage.getItem(STORAGE_KEY) || '[]');
    return Array.isArray(a) ? a : [];
  }catch(err){
    console.error('readAll failed', err);
    return [];
  }
}

// 保存できたら true
function writeAll(all){
  try{
    localStorage.setItem(STORAGE_KEY, JSON.stringify(all));
    chloeSoon();
    return true;
  }catch(err){
    console.error('writeAll failed', err);
    showToast('この端末に保存できませんでした');
    return false;
  }
}

function localPut(it){
  const all = readAll().filter(i => i.id !== it.id);
  all.unshift(it);
  return writeAll(all);
}
function localPatch(id, patch){
  return writeAll(readAll().map(i => i.id === id ? Object.assign({}, i, patch) : i));
}
function localRemove(id){
  return writeAll(readAll().filter(i => i.id !== id));
}
