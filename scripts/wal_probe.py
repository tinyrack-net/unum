"""PostgreSQL crash during an attachment write. Run via verify.py test --profile external."""

from concurrent.futures import ThreadPoolExecutor
import subprocess
import time


def check(condition, message):
    if not condition:
        raise RuntimeError(message)


def check_upload_crash(stack, admin, core_id, pg_id, moto_port):
    import boto3

    # Always address the ephemeral host fixture, never the default AWS endpoint.
    s3 = boto3.client('s3', endpoint_url=f'http://127.0.0.1:{moto_port}',
                      region_name=stack.env['AWS_REGION'], aws_access_key_id=stack.env['AWS_ACCESS_KEY_ID'],
                      aws_secret_access_key=stack.env['AWS_SECRET_ACCESS_KEY'])

    def objects():
        page = s3.list_objects_v2(Bucket='test')
        check(not page['IsTruncated'], 'Unexpected fixture bucket size')
        return {item['Key'] for item in page.get('Contents', [])}

    def upload(name):
        return admin.request('POST', 'attachments?name=' + name, content=name.encode()).json()['id']

    def read(ident):
        return admin.request('GET', 'attachments/' + ident).content

    admin.request('POST', 'attachments?name=empty.txt', content=b'', status=400)
    admin.request('POST', 'attachments?name=broken.png', content=b'\x89PNG\r\n\x1a\ninvalid', status=400)
    # S3 PUT precedes the metadata transaction. Hold only this synthetic row,
    # after INSERT but before COMMIT, and observe its backend before signalling.
    stack.pg("""CREATE FUNCTION public.pause_upload() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN PERFORM pg_sleep(60); RETURN NEW; END $$;
        CREATE TRIGGER hold_upload AFTER INSERT ON public.attachments FOR EACH ROW
        WHEN (NEW.name='inflight.txt') EXECUTE FUNCTION public.pause_upload()""")
    stack.pg('CHECKPOINT', admin=True)
    first = upload('committed.txt')
    baseline = objects()
    with ThreadPoolExecutor(max_workers=1) as pool:
        pending = pool.submit(admin.request, 'POST', 'attachments?name=inflight.txt',
                              content=b'inflight', status=500)
        deadline = time.monotonic() + 12
        while stack.pg("""SELECT count(*) FROM pg_stat_activity WHERE datname=current_database()
                AND usename=current_user AND application_name='unum-core'
                AND wait_event='PgSleep' AND query LIKE 'INSERT INTO attachments%'""") != '1':
            check(not pending.done() and time.monotonic() < deadline, 'Missing in-flight attachment INSERT')
            time.sleep(.1)
        current = objects()
        check(baseline < current and len(current - baseline) == 1, 'Expected one pending S3 object')
        if stack.inspect('postgres')['Id'] != pg_id:
            stack.ownership_conflict = True
            raise RuntimeError('PostgreSQL replaced before kill; skipping teardown')
        check(not pending.done(), 'Upload already completed')
        stack.run('docker', 'kill', '-s', 'SIGKILL', pg_id)
        check(stack.run('docker', 'wait', pg_id, timeout=10).strip() == b'137', 'Expected PostgreSQL SIGKILL')
        response = pending.result(timeout=12)
        check(response.json() == {'error': 'File upload failed.'}, 'Unexpected upload failure body')
        print('Invalid uploads: HTTP 400. PostgreSQL SIGKILL (137) during INSERT: sanitized HTTP 500.')

    stack.run('docker', 'start', pg_id)
    deadline = time.monotonic() + 30
    while stack.run('docker', 'inspect', '-f', '{{.State.Health.Status}}', pg_id).strip() != b'healthy':
        check(time.monotonic() < deadline, 'PostgreSQL did not recover')
        time.sleep(.3)
    logs = subprocess.check_output(['docker', 'logs', pg_id], env=stack.env, stderr=subprocess.STDOUT, timeout=15)
    check(all(marker in logs for marker in (b'database system was interrupted', b'redo starts at', b'redo done at')),
          'Missing PostgreSQL crash recovery evidence')
    check(stack.inspect('core')['Id'] == core_id and stack.inspect('postgres')['Id'] == pg_id,
          'Unexpected replacement during WAL recovery')
    check(stack.pg("SELECT count(*) FROM public.attachments WHERE name='inflight.txt'") == '0',
          'Uncommitted metadata survived')
    check(objects() == baseline, 'Unexpected objects after interrupted upload')
    check(read(first) == b'committed.txt', 'Committed file lost')
    check(read(upload('new.txt')) == b'new.txt', 'Post-recovery upload failed')
    print('WAL redo verified; same core, no orphan, committed and new files readable.')
