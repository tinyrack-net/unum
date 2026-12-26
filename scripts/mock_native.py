"""Native protocol fixtures. Fail closed on wrong credentials, routes or tool history."""
import json


def native(handler):
    vendor = handler.path.split('/')[1]
    if vendor not in ('anthropic', 'gemini', 'openai-responses'):
        return False
    key = {'anthropic': 'x-api-key', 'gemini': 'x-goog-api-key', 'openai-responses': 'authorization'}[vendor]
    expected = 'Bearer fixture' if key == 'authorization' else 'fixture'
    if (handler.headers.get(key) != expected or
            (vendor == 'anthropic' and handler.headers.get('anthropic-version') != '2023-06-01') or
            (key != 'authorization' and 'authorization' in handler.headers)):
        handler.send_json(403, {'error': 'wrong authentication'})
        return True
    if handler.command == 'GET':
        if vendor == 'gemini':
            handler.send_json(200, {'models': [{'name': 'models/embed', 'supportedGenerationMethods': ['embedContent']},
                                               {'name': 'models/native', 'supportedGenerationMethods': ['generateContent']}]})
        elif handler.path == '/anthropic/models/manual':
            handler.send_json(200, {'id': 'manual', 'max_tokens': 37000})
        elif vendor == 'anthropic':
            handler.send_json(200, {'data': [{'id': 'native', 'max_input_tokens': 200000, 'max_tokens': 53123}]})
        else:
            handler.send_json(200, {'data': [{'id': 'native'}]})
        return True
    body = json.loads(handler.rfile.read(int(handler.headers['content-length'])))
    try:
        events = reply(vendor, handler.path, body)
    except (AssertionError, KeyError, IndexError):
        handler.send_json(400, {'error': 'unexpected native request'})
        return True
    data = ''.join('data: ' + json.dumps(event, ensure_ascii=False) + '\r\n\r\n' for event in events).encode()
    handler.send_response(200)
    handler.send_header('content-type', 'text/event-stream')
    handler.send_header('content-length', str(len(data)))
    handler.end_headers()
    handler.wfile.write(data)
    return True


def reply(vendor, path, b):
    if vendor == 'gemini':
        assert path == '/gemini/models/native:streamGenerateContent?alt=sse'
        assert b['systemInstruction']['parts'][0]['text'] and b['tools'][0]['functionDeclarations']
        contents = b['contents']
        if len(contents) == 1:
            parts = [{'thought': True, 'text': 'Check environments'},
                     {'functionCall': {'name': 'env_list', 'args': {}}, 'thoughtSignature': 'PRIVATE_SIGNATURE'}]
        else:
            assert contents[-2]['parts'][0]['thoughtSignature'] == 'PRIVATE_SIGNATURE'
            assert contents[-1]['parts'][0]['functionResponse']['name'] == 'env_list'
            parts = [{'text': 'native 완료'}]
        return [{'candidates': [{'content': {'parts': parts}, 'finishReason': 'STOP'}]}]
    if vendor == 'anthropic' and b['model'] == 'manual':
        assert b['max_tokens'] == 37000 and b['stream']
        return [{'type': 'content_block_delta', 'index': 0, 'delta': {'type': 'text_delta', 'text': 'manual OK'}},
                {'type': 'message_stop'}]
    assert b['model'] == 'native' and b['stream']
    if vendor == 'anthropic':
        assert b['max_tokens'] == 53123
        assert path == '/anthropic/messages' and b['system'] and b['tools'][0]['input_schema']
        if len(b['messages']) == 1:
            return [{'type': 'content_block_start', 'index': 1, 'content_block': {
                        'type': 'tool_use', 'id': 'use1', 'name': 'env_list', 'input': {}}},
                    *[{'type': 'content_block_delta', 'index': 1, 'delta': {
                        'type': 'input_json_delta', 'partial_json': s}} for s in ['{', '}']],
                    {'type': 'content_block_stop', 'index': 1}, {'type': 'message_stop'}]
        assert b['messages'][-1]['content'][0]['tool_use_id'] == 'use1'
        return [{'type': 'content_block_delta', 'index': 0, 'delta': {'type': 'text_delta', 'text': 'native 완료'}},
                {'type': 'message_stop'}]
    assert path == '/openai-responses/responses' and b['instructions'] and not b['store']
    assert b['tools'][0]['type'] == 'function' and b['tools'][0]['parameters']
    if len(b['input']) == 1:
        return [{'type': 'response.completed', 'response': {'status': 'completed', 'output': [
            {'type': 'reasoning', 'id': 'rs_1', 'encrypted_content': 'PRIVATE_SIGNATURE'},
            {'type': 'function_call', 'name': 'env_list', 'call_id': 'call1', 'arguments': '{}'}]}}]
    assert b['input'][-1]['type'] == 'function_call_output' and b['input'][-1]['call_id'] == 'call1'
    assert b['input'][-3]['encrypted_content'] == 'PRIVATE_SIGNATURE'
    return [{'type': 'response.output_text.delta', 'delta': text} for text in ('native ', '완료')] + [
        {'type': 'response.completed', 'response': {'status': 'completed', 'output': []}}]
