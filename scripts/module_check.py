"""Run the existing browser and vault scenarios against disposable Rust modules."""
import atexit
import json
import subprocess
import tempfile

import httpx


def client():
    tmp = tempfile.TemporaryDirectory()
    proc = subprocess.Popen(['target/debug/examples/module_check', tmp.name], text=True,
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE)

    @atexit.register
    def close():
        proc.stdin.close()
        proc.wait(timeout=10)
        tmp.cleanup()

    def invoke(request):
        data = json.loads(request.content) if request.content else None
        print(json.dumps([request.method, request.url.path, data]), file=proc.stdin, flush=True)
        status, result = json.loads(proc.stdout.readline())
        return httpx.Response(status, json=result)

    return httpx.Client(base_url='http://fixture', transport=httpx.MockTransport(invoke))
