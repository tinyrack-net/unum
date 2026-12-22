// Pod source. Opening a view is read-only, so create the schema on first submit.
export default async function expenses(fields, { DB, storage }) {
  const escape = s => s.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;');
  const form = `<form>
    <input name="item" type="text"><input name="amount" type="text">
    <button name="action" value="add">추가</button>
  </form>`;
  let ready = await storage.get('ready');
  let warning = '';
  if (fields.action === 'add') {
    const item = (fields.item ?? '').trim();
    if (!item || item.length > 80 || !/^[1-9][0-9]{0,8}$/.test(fields.amount ?? '')) {
      warning = '<p>항목은 80자 이내로, 금액은 1~9자리 양의 정수로 입력하세요.</p>';
    } else {
      if (!ready) {
        await DB.prepare('CREATE TABLE expenses(id INTEGER PRIMARY KEY, item TEXT NOT NULL, amount INTEGER NOT NULL)').run();
        await storage.set('ready', true);
        ready = true;
      }
      await DB.prepare('INSERT INTO expenses(item,amount) VALUES (?,?)').bind(item, Number(fields.amount)).run();
    }
  }
  let total = 0;
  let rows = [];
  if (ready) {
    total = (await DB.prepare('SELECT sum(amount) AS total FROM expenses').first()).total;
    rows = (await DB.prepare('SELECT item,amount FROM expenses ORDER BY id DESC LIMIT 10').all()).results;
  }
  return `<h1>지출 기록</h1><p>합계 <strong>${total}원</strong></p>${warning}${form}
    <h2>최근 지출</h2><ul>${rows.map(row => `<li>${escape(row.item)} · ${row.amount}원</li>`).join('')}</ul>`;
}
