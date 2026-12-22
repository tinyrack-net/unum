const DB = {prepare(sql) {
    function statement(params) {
        async function execute() {
            const raw = podSql(sql, JSON.stringify(params));
            if (!raw) throw Error('Capsule SQL failed');
            return JSON.parse(raw);
        }
        return { bind: (...values) => statement(values), all: execute, run: execute,
            async first() { return (await execute()).results[0] ?? null; } };
    }
    return statement([]);
}};
