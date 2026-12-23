async def wait_panel_closed(page, cid):
    # Reload after the asynchronous IndexedDB close has committed.
    await page.wait_for_function('''async key => {
      const request = indexedDB.open('unum_chat_drafts');
      const db = await new Promise(resolve => request.onsuccess = () => resolve(request.result));
      const rows = db.transaction('drafts').objectStore('drafts').getAll();
      db.close();
      return await new Promise(resolve => rows.onsuccess = () =>
        resolve(rows.result.some(r => r.key === key && r.json === null)));
    }''', arg=':desktop:panel:' + cid, timeout=5000)
