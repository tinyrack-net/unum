// The request supplies the complete list, newest first.
export function expenses(items) {
  if (!Array.isArray(items) || items.length > 100) return {error:'한 번에 최대 100건까지 계산할 수 있어요.'};
  const rows = [];
  let total = 0;
  for (const row of items) {
    const item = typeof row?.item === 'string' ? row.item.trim() : '';
    if (!item || item.length > 80 || !Number.isInteger(row.amount) || row.amount < 1 || row.amount > 999999999) {
      return {error:'항목은 80자 이내로, 금액은 1~9자리 양의 정수로 입력하세요.'};
    }
    rows.push({item, amount:row.amount});
    total += row.amount;
  }
  return {total, items:rows};
}
