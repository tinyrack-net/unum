export async function addExpense({ DB, storage }, fields) {
  const item = typeof fields?.item === 'string' ? fields.item.trim() : '';
  const amount = fields?.amount;
  if (!item || item.length > 80 || !['number', 'string'].includes(typeof amount) ||
      !/^[1-9][0-9]{0,8}$/.test(String(amount))) {
    return '항목은 80자 이내로, 금액은 1~9자리 양의 정수로 입력하세요.';
  }
  if (!await storage.get('ready')) {
    await DB.prepare('CREATE TABLE expenses(id INTEGER PRIMARY KEY, item TEXT NOT NULL, amount INTEGER NOT NULL)').run();
    await storage.set('ready', true);
  }
  await DB.prepare('INSERT INTO expenses(item, amount) VALUES (?, ?)').bind(item, Number(amount)).run();
  return '';
}

export async function expenses({ DB, storage }) {
  if (!await storage.get('ready')) return { total: 0, items: [] };
  const { total } = await DB.prepare('SELECT sum(amount) AS total FROM expenses').first();
  const { results: items } = await DB.prepare('SELECT item, amount FROM expenses ORDER BY id DESC LIMIT 10').all();
  return { total, items };
}
