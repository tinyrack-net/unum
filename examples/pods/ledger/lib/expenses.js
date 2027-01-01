export async function setup({ db }) {
  await db.migrate(1, 'CREATE TABLE expenses(id bigint generated always as identity primary key, item text not null, amount integer not null)');
}

export async function addExpense({ db, storage }, fields) {
  const item = typeof fields?.item === 'string' ? fields.item.trim() : '';
  const amount = fields?.amount;
  if (!item || item.length > 80 || !['number', 'string'].includes(typeof amount) ||
      !/^[1-9][0-9]{0,8}$/.test(String(amount))) {
    return '항목은 80자 이내로, 금액은 1~9자리 양의 정수로 입력하세요.';
  }
  if (db) {
    await db.execute('INSERT INTO expenses(item, amount) VALUES ($1, $2)', [item, Number(amount)]);
  } else {
    // Unsaved previews have only per-preview KV, never an installed database.
    const items = await storage.get('preview') || [];
    await storage.set('preview', [{item, amount: Number(amount)}, ...items]);
  }
  return '';
}

export async function expenses({ db, storage }) {
  if (!db) {
    const items = await storage.get('preview') || [];
    return {total: items.reduce((sum, row) => sum + row.amount, 0), items: items.slice(0, 10)};
  }
  const { total } = await db.one('SELECT coalesce(sum(amount), 0) AS total FROM expenses');
  const items = await db.query('SELECT item, amount FROM expenses ORDER BY id DESC LIMIT 10');
  return { total, items };
}
