// Single-file views use KV. See ledger/ for a project with PostgreSQL storage.
export default async function expenses(fields, { storage }) {
  const escape = s => s.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;');
  const form = `<form>
    <input name="item" type="text"><input name="amount" type="text">
    <button name="action" value="add">추가</button>
  </form>`;
  let { total, rows } = await storage.get('expenses') ?? { total: 0, rows: [] };
  let warning = '';
  if (fields.action === 'add') {
    const item = (fields.item ?? '').trim();
    if (!item || item.length > 80 || !/^[1-9][0-9]{0,8}$/.test(fields.amount ?? '')) {
      warning = '<p>항목은 80자 이내로, 금액은 1~9자리 양의 정수로 입력하세요.</p>';
    } else {
      const amount = Number(fields.amount);
      total += amount;
      rows = [{ item, amount }, ...rows.slice(0, 9)];
      await storage.set('expenses', { total, rows });
    }
  }
  return `<h1>지출 기록</h1><p>합계 <strong>${total}원</strong></p>${warning}${form}
    <h2>최근 지출</h2><ul>${rows.map(row => `<li>${escape(row.item)} · ${row.amount}원</li>`).join('')}</ul>`;
}
