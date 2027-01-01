// One submitted expense per calculation. No previous submission is implied.
export default async function expenses(fields) {
  const escape = s => s.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;');
  const form = `<form>
    <input name="item" type="text"><input name="amount" type="text">
    <button name="action" value="add">계산</button>
  </form>`;
  let result = '';
  if (fields.action === 'add') {
    const item = typeof fields.item === 'string' ? fields.item.trim() : '';
    result = !item || item.length > 80 || !/^[1-9][0-9]{0,8}$/.test(fields.amount ?? '')
      ? '<p>항목은 80자 이내로, 금액은 1~9자리 양의 정수로 입력하세요.</p>'
      : `<p>${escape(item)} · <strong>${Number(fields.amount)}원</strong></p>`;
  }
  return `<h1>단일 지출 계산</h1>${form}${result}`;
}
