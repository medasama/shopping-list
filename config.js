// 接続先の設定。自分用の品物は端末の中だけに保存し、「家族」に追加した品物だけをこのサーバーに置く。
// ここに書いてよいのは公開用キーだけ。品物は合言葉で参加した端末だけが読める（supabase/schema.sql）。
window.APP_CONFIG = {
  supabaseUrl: 'https://edfrjxjdzxutcjeayfac.supabase.co',
  supabaseKey: 'sb_publishable_GVtanlT_gDwSEQSsZPC_NQ_nEK-60x2',
  // 招待文に入れる短いアドレス（同じアプリ。どのアドレスから開いても、同じ合言葉なら同じ家族のリストになる）
  inviteUrl: 'https://medaka-list.vercel.app/',
  // 以前の保存先から品物を移すための設定。このURLで開いたときだけ「前のリスト」を探す
  oldTable: 'shopping_items',
  oldHost: 'shopping-list-h9vx.vercel.app'
};
