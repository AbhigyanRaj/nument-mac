// Hand-written synthetic SSE streams (scrubbed shapes of real gateway responses). Kept as Swift so the
// package needs no resource declarations.
enum SSEFixtures {
    static let all: [String: String] = [
        "chat-text.sse": #"""
data: {"choices":[{"index":0,"delta":{"role":"assistant","content":"Hi"}}]}

data: {"choices":[{"index":0,"delta":{"content":" there"}}]}

data: {"choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}

data: [DONE]

"""#,
        "chat-tool.sse": #"""
data: {"id":"c1","choices":[{"index":0,"delta":{"role":"assistant","content":null,"tool_calls":[{"index":0,"id":"call_x","type":"function","function":{"name":"files__move","arguments":""}}]}}]}

data: {"id":"c1","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{\"to\":"}}]}}]}

data: {"id":"c1","choices":[{"index":0,"delta":{"tool_calls":[{"index":1,"id":"call_y","type":"function","function":{"name":"get_weather","arguments":"{}"}}]}}]}

data: {"id":"c1","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"~/Docs\"}"}}]}}]}

data: {"id":"c1","choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]}

data: {"id":"c1","choices":[],"usage":{"prompt_tokens":50,"completion_tokens":20,"total_tokens":70,"prompt_tokens_details":{"cached_tokens":32}}}

data: [DONE]

"""#,
        "gemini-error.sse": #"""
data: {"candidates": [{"content": {"parts": [{"text": "Hi"}],"role": "model"},"index": 0}]}

data: {"error": {"code": 503, "message": "The model is overloaded. Please try again later.", "status": "UNAVAILABLE"}}

"""#,
        "gemini-text.sse": #"""
data: {"candidates": [{"content": {"parts": [{"text": "Hello"}],"role": "model"},"index": 0}],"usageMetadata": {"promptTokenCount": 8,"candidatesTokenCount": 1}}

data: {"candidates": [{"content": {"parts": [{"text": " to you!","thoughtSignature": "XYZ"}],"role": "model"},"finishReason": "STOP","index": 0}],"usageMetadata": {"promptTokenCount": 8,"candidatesTokenCount": 4,"totalTokenCount": 12}}

"""#,
        "gemini-tool.sse": #"""
data: {"candidates": [{"content": {"parts": [{"text": "thinking...", "thought": true}],"role": "model"},"index": 0}],"usageMetadata": {"promptTokenCount": 87,"totalTokenCount": 90}}

data: {"candidates": [{"content": {"parts": [{"functionCall": {"name": "get_weather","args": {"city": "Pune"},"id": "call_1"},"thoughtSignature": "SIG_A"}],"role": "model"},"index": 0}],"usageMetadata": {"promptTokenCount": 87,"candidatesTokenCount": 16,"totalTokenCount": 103}}

data: {"candidates": [{"content": {"parts": [{"functionCall": {"name": "get_weather","args": {"city": "Delhi"},"id": "call_2"}}],"role": "model"},"index": 0}],"usageMetadata": {"promptTokenCount": 87,"candidatesTokenCount": 32,"totalTokenCount": 119}}

data: {"candidates": [{"content": {"parts": [{"text": ""}],"role": "model"},"finishReason": "STOP","index": 0}],"usageMetadata": {"promptTokenCount": 87,"cachedContentTokenCount": 40,"candidatesTokenCount": 32,"thoughtsTokenCount": 5,"totalTokenCount": 124}}

"""#,
        "responses-error.sse": #"""
data: {"type":"response.created","response":{"id":"resp_3","status":"in_progress"},"sequence_number":0}

data: {"type":"response.output_text.delta","item_id":"msg_1","output_index":0,"content_index":0,"delta":"Let me","sequence_number":1}

event: error
data: {"type":"error","code":"server_error","message":"The server had an error while processing your request.","sequence_number":2}

"""#,
        "responses-failed.sse": #"""
data: {"type":"response.created","response":{"id":"resp_4","status":"in_progress"},"sequence_number":0}

data: {"type":"response.failed","response":{"id":"resp_4","status":"failed","error":{"code":"rate_limit_exceeded","message":"Rate limit reached"}},"sequence_number":1}

"""#,
        "responses-incomplete.sse": #"""
data: {"type":"response.output_text.delta","item_id":"msg_1","delta":"A very long","sequence_number":1}

data: {"type":"response.incomplete","response":{"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"usage":{"input_tokens":10,"output_tokens":16}},"sequence_number":2}

"""#,
        "responses-parallel.sse": #"""
data: {"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","id":"fc_1","call_id":"call_1","name":"get_weather","arguments":"","status":"in_progress"},"sequence_number":1}

data: {"type":"response.output_item.added","output_index":1,"item":{"type":"function_call","id":"fc_2","call_id":"call_2","name":"get_weather","arguments":"","status":"in_progress"},"sequence_number":2}

data: {"type":"response.function_call_arguments.delta","item_id":"fc_2","output_index":1,"delta":"{\"city\":\"Delhi\"}","sequence_number":3}

data: {"type":"response.function_call_arguments.delta","item_id":"fc_1","output_index":0,"delta":"{\"city\":","sequence_number":4}

data: {"type":"response.function_call_arguments.delta","item_id":"fc_1","output_index":0,"delta":"\"Pune\"}","sequence_number":5}

data: {"type":"response.function_call_arguments.done","item_id":"fc_1","output_index":0,"arguments":"{\"city\":\"Pune\"}","sequence_number":6}

data: {"type":"response.function_call_arguments.done","item_id":"fc_2","output_index":1,"arguments":"{\"city\":\"Delhi\"}","sequence_number":7}

data: {"type":"response.output_item.done","output_index":0,"item":{"type":"function_call","id":"fc_1","call_id":"call_1","name":"get_weather","arguments":"{\"city\":\"Pune\"}","status":"completed"},"sequence_number":8}

data: {"type":"response.output_item.done","output_index":1,"item":{"type":"function_call","id":"fc_2","call_id":"call_2","name":"get_weather","arguments":"{\"city\":\"Delhi\"}","status":"completed"},"sequence_number":9}

data: {"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":78,"input_tokens_details":{"cached_tokens":0},"output_tokens":57}},"sequence_number":10}

data: [DONE]

"""#,
        "responses-text.sse": #"""
data: {"type":"response.created","response":{"id":"resp_1","status":"in_progress","output":[]},"sequence_number":0}

data: {"type":"response.output_item.added","output_index":0,"item":{"type":"message","id":"msg_1","role":"assistant","status":"in_progress","content":[]},"sequence_number":1}

: keep-alive

data: {"type":"response.output_text.delta","item_id":"msg_1","output_index":0,"content_index":0,"delta":"Done — sent","sequence_number":2}

data: {"type":"response.output_text.delta","item_id":"msg_1","output_index":0,"content_index":0,"delta":" to ⟨PERSON_1⟩.\n⁂\n- invoice.pdf","sequence_number":3}

data: {"type":"response.output_text.done","item_id":"msg_1","output_index":0,"content_index":0,"text":"Done — sent to ⟨PERSON_1⟩.\n⁂\n- invoice.pdf","sequence_number":4}

data: {"type":"response.completed","response":{"id":"resp_1","status":"completed","usage":{"input_tokens":1200,"input_tokens_details":{"cached_tokens":1024},"output_tokens":14,"output_tokens_details":{"reasoning_tokens":0},"total_tokens":1214}},"sequence_number":5}

data: [DONE]

"""#,
        "responses-tool.sse": #"""
data: {"type":"response.created","response":{"id":"resp_2","status":"in_progress","output":[]},"sequence_number":0}

data: {"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","id":"fc_1","call_id":"call_A","name":"files__move","arguments":"","status":"in_progress"},"sequence_number":1}

data: {"type":"response.function_call_arguments.delta","item_id":"fc_1","output_index":0,"delta":"{\"paths\":[\"a.pdf\"],","sequence_number":2}

data: {"type":"response.function_call_arguments.delta","item_id":"fc_1","output_index":0,"delta":"\"to\":\"~/Docs\"}","sequence_number":3}

data: {"type":"response.function_call_arguments.done","item_id":"fc_1","output_index":0,"arguments":"{\"paths\":[\"a.pdf\"],\"to\":\"~/Docs\"}","sequence_number":4}

data: {"type":"response.output_item.done","output_index":0,"item":{"type":"function_call","id":"fc_1","call_id":"call_A","name":"files__move","arguments":"{\"paths\":[\"a.pdf\"],\"to\":\"~/Docs\"}","status":"completed"},"sequence_number":5}

data: {"type":"response.completed","response":{"id":"resp_2","status":"completed","usage":{"input_tokens":300,"input_tokens_details":{"cached_tokens":0},"output_tokens":25,"total_tokens":325}},"sequence_number":6}

data: [DONE]

"""#,
    ]
}
