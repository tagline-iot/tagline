#include "quickjs.h"

JSValue kvstore_js_undefined(void) { return JS_UNDEFINED; }
JSValue kvstore_js_null(void) { return JS_NULL; }
JSValue kvstore_js_exception(void) { return JS_EXCEPTION; }

void kvstore_copy_bytes(uint8_t *dst, const uint8_t *src, size_t len) {
    if (len != 0) memcpy(dst, src, len);
}

int kvstore_to_bytes(JSContext *ctx, JSValueConst value, uint8_t *dst, size_t capacity) {
    size_t length = 0;
    const char *text = JS_ToCStringLen2(ctx, &length, value, false);
    if (text == NULL || length != capacity) {
        if (text != NULL) JS_FreeCString(ctx, text);
        return -1;
    }
    kvstore_copy_bytes(dst, (const uint8_t *)text, length);
    JS_FreeCString(ctx, text);
    return (int)length;
}

JSModuleDef *tagline_js_module_def(JSValueConst value) {
    return (JSModuleDef *)JS_VALUE_GET_PTR(value);
}
