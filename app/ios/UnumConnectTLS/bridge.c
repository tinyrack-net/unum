#include <Security/Security.h>
#include <stdint.h>
#include <string.h>
// Caller lends a trusted handle. Reject other token types, curves and key classes.
int probe_retain(SecKeyRef key) {
    if (!key) return 0;
    CFDictionaryRef d = SecKeyCopyAttributes(key);
    if (!d) return 0;
    CFNumberRef size = CFDictionaryGetValue(d,kSecAttrKeySizeInBits);
    int bits = 0;
#define MATCH(k,v) (CFDictionaryGetValue(d,k) && CFEqual(CFDictionaryGetValue(d,k),v))
    int ok = MATCH(kSecAttrTokenID,kSecAttrTokenIDSecureEnclave) &&
        MATCH(kSecAttrKeyClass,kSecAttrKeyClassPrivate) &&
        MATCH(kSecAttrKeyType,kSecAttrKeyTypeECSECPrimeRandom) &&
        size && CFGetTypeID(size)==CFNumberGetTypeID() &&
        CFNumberGetValue(size,kCFNumberIntType,&bits) && bits==256 &&
        SecKeyIsAlgorithmSupported(key,kSecKeyOperationTypeSign,kSecKeyAlgorithmECDSASignatureMessageX962SHA256);
    CFRelease(d);
    if (ok) CFRetain(key);
    return ok;
}
void probe_release(SecKeyRef key) { CFRelease(key); }
int probe_sign(SecKeyRef key,const uint8_t *msg,size_t len,uint8_t out[72]) {
    if (len>INTPTR_MAX) return 0;
    CFDataRef input=CFDataCreate(NULL,msg,(CFIndex)len);
    if (!input) return 0;
    CFErrorRef err=NULL;
    CFDataRef der=SecKeyCreateSignature(key,kSecKeyAlgorithmECDSASignatureMessageX962SHA256,input,&err);
    CFRelease(input);
    CFIndex n=der ? CFDataGetLength(der) : 0;
    if (err || n<8 || n>72) n=0;
    if (n) memcpy(out,CFDataGetBytePtr(der),n);
    if (der) CFRelease(der);
    if (err) CFRelease(err);
    return (int)n;
}
