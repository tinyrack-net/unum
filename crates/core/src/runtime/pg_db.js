const db = (() => {
    const request = frame => call({db: frame}).value;
    function statement(op, sql, params) {
        if (typeof sql !== 'string' || !Array.isArray(params)) {
            throw new TypeError('Expected SQL and a parameter array');
        }
        // Pass PostgreSQL placeholders and parameters separately, without rewriting SQL.
        return request({op, sql, params});
    }
    async function query(sql, params = []) {
        const value = statement('query', sql, params);
        return Array.isArray(value) ? value : value.rows;
    }
    async function one(sql, params = []) {
        return statement('one', sql, params)[0] ?? null;
    }
    async function execute(sql, params = []) {
        const value = statement('execute', sql, params);
        return typeof value === 'number' ? value : value.rowCount;
    }

    // The host owns the transaction and denies external interactions until it ends.
    let active = false;
    async function transaction(callback) {
        if (typeof callback !== 'function') throw new TypeError('Expected a transaction callback');
        if (active) throw new Error('Nested transactions are not supported');
        const before = JSON.stringify(state);
        request({op: 'begin'});
        active = true;
        try {
            const result = await callback(db);
            request({op: 'commit'});
            return result;
        } catch (error) {
            try { request({op: 'rollback'}); } catch { /* Preserve the original failure. */ }
            for (const key of Object.keys(state)) delete state[key];
            Object.defineProperties(state, Object.getOwnPropertyDescriptors(JSON.parse(before)));
            throw error;
        } finally {
            active = false;
        }
    }
    async function* iterate(sql, params = []) {
        const {cursor} = statement('open', sql, params);
        try {
            for (;;) {
                const {rows, done} = request({op: 'next', cursor});
                for (const row of rows) yield row;
                if (done) break;
            }
        } finally {
            request({op: 'close', cursor});
        }
    }
    async function migrate(version, sql) {
        if (typeof sql !== 'string' || !sql.trim()) throw new TypeError('Expected one SQL statement');
        // Send a single statement. PostgreSQL parses it on the host (including quoted semicolons).
        return request({op: 'migrate', version, sql});
    }
    function prepare(sql) {
        function bind(...params) {
            return Object.freeze({
                bind,
                first: () => one(sql, params),
                async all() { return {results: await query(sql, params), meta: {changes: 0}}; },
                async run() { return {results: [], meta: {changes: await execute(sql, params)}}; },
            });
        }
        return bind();
    }
    return Object.freeze({query, one, execute, transaction, iterate, migrate, prepare});
})();
const DB = db;
