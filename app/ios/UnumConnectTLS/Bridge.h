#pragma once
#include <Security/Security.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
// Synchronous, copy both borrowed buffers before returning. No reentry.
// state: 0 handshaking, 1 ready, 2 peer closed (call close), 3 disposed.
typedef void (*IBEmit)(void *ctx,uint64_t id,int32_t state,const uint8_t *wire,size_t wn,const uint8_t *plain,size_t pn);
// Borrowed key and 65-byte uncompressed public point. Output capacity >= 4096.
int32_t ib_issue(SecKeyRef key,const uint8_t *point,size_t n,uint8_t *out,size_t capacity,size_t *written);
int32_t ib_open(SecKeyRef key,const uint8_t *clientDER,size_t n,const uint8_t *serverSHA256,size_t pn,const uint8_t *hostUTF8,size_t hn,IBEmit cb,void *ctx);
int32_t ib_receive(uint64_t id,const uint8_t *wire,size_t n,IBEmit cb,void *ctx);
int32_t ib_write(uint64_t id,const uint8_t *plain,size_t n,IBEmit cb,void *ctx);
int32_t ib_close(uint64_t id,IBEmit cb,void *ctx);
#ifdef __cplusplus
}
#endif
