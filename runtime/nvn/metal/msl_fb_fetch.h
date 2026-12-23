// Rewrite MSL fragment texture reads of a colour attachment into Metal Framebuffer Fetch (`[[color(K)]]`).
// Mirrors runtime/nvn/vulkan/glsl_input_att.h for Apple Silicon TBDR GPUs:
//   - `, texture2d<float> tN [[texture(N)]]` -> `, float4 fb_cK [[color(K)]]` (deduplicated per attachment K)
//   - `tN.sample(sN, ...)`                   -> `fb_cK` (swallowing any nested `snap_vs2(..., tN, ...)` inside `.sample(...)`)
// Refuses non-2D/depth textures, explicit texel offsets (`int2(...)`), or any other use of `tN`
// (`read`, `gather`, `sample_compare`, `get_width`, `calculate_clamped_lod`, etc.), returning NULL with a reason in `why`.
#pragma once
#include <ctype.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct { char *p; size_t n, cap; } MffBuf;

static bool mff_put(MffBuf *b, const char *s, size_t n) {
    if (b->n + n + 1 > b->cap) {
        size_t c = b->cap ? b->cap : 4096;
        while (c < b->n + n + 1) c *= 2;
        char *q = (char *)realloc(b->p, c);
        if (!q) return false;
        b->p = q;
        b->cap = c;
    }
    memcpy(b->p + b->n, s, n);
    b->n += n;
    b->p[b->n] = 0;
    return true;
}

static bool mff_ident(char c) { return isalnum((unsigned char)c) || c == '_'; }

static const char *mff_tok_end(const char *s) {
    while (mff_ident(*s)) s++;
    return s;
}

static const char *mff_ws(const char *s) {
    while (*s == ' ' || *s == '\t' || *s == '\n' || *s == '\r') s++;
    return s;
}

static bool mff_tok_is(const char *s, const char *e, const char *word) {
    size_t n = strlen(word);
    return (size_t)(e - s) == n && !memcmp(s, word, n);
}

// Position of the closing ')' matching '(' at s, or NULL.
static const char *mff_match_paren(const char *s) {
    int depth = 0;
    for (; *s; s++) {
        if (*s == '(') depth++;
        else if (*s == ')' && --depth == 0) return s;
    }
    return NULL;
}

// Check if top-level arguments inside `sample(...)` contain an explicit texel offset `int2(`.
static bool mff_has_top_level_int2(const char *lp, const char *rp) {
    int depth = 0;
    for (const char *s = lp + 1; s < rp;) {
        if (*s == '(') { depth++; s++; continue; }
        if (*s == ')') { depth--; s++; continue; }
        if (depth == 0 && mff_ident(*s)) {
            const char *e = mff_tok_end(s);
            if (mff_tok_is(s, e, "int2") && *mff_ws(e) == '(') return true;
            s = e;
            continue;
        }
        s++;
    }
    return false;
}

// Rewrite `src` so fragment textures `slot[0..n)` read colour attachments `att[0..n)` via `[[color(K)]]`.
// Returns a malloc'd MSL string on success, or NULL with a diagnostic reason in `why`.
static char *msl_fb_fetch(const char *src, const uint8_t *slot, const uint8_t *att, int n, char *why, size_t whylen) {
#define MFF_FAIL(...) do { snprintf(why, whylen, __VA_ARGS__); free(cur); return NULL; } while (0)
    if (!src || n <= 0) { snprintf(why, whylen, "invalid input"); return NULL; }
    char *cur = strdup(src);
    if (!cur) { snprintf(why, whylen, "out of memory"); return NULL; }
    uint32_t emitted_att_mask = 0;

    for (int i = 0; i < n; i++) {
        char name[16], fbvar[24];
        snprintf(name, sizeof name, "t%u", (unsigned)slot[i]);
        snprintf(fbvar, sizeof fbvar, "fb_c%u", (unsigned)att[i]);

        // 1. Find and rewrite parameter declaration: `, texture2d<float> tN [[texture(N)]]`
        const char *decl = NULL, *attr_end = NULL;
        for (const char *s = cur; *s;) {
            if (!mff_ident(*s)) { s++; continue; }
            const char *e = mff_tok_end(s);
            if (mff_tok_is(s, e, name)) {
                const char *a = mff_ws(e);
                if (a[0] == '[' && a[1] == '[') {
                    const char *k = mff_ws(a + 2);
                    const char *ke = mff_tok_end(k);
                    if (mff_tok_is(k, ke, "texture")) {
                        const char *lp = mff_ws(ke);
                        const char *rp = *lp == '(' ? mff_match_paren(lp) : NULL;
                        const char *cl = rp ? mff_ws(rp + 1) : NULL;
                        if (cl && cl[0] == ']' && cl[1] == ']') {
                            decl = s;
                            attr_end = cl + 2;
                            break;
                        }
                    }
                }
            }
            s = e;
        }
        if (!decl) MFF_FAIL("no [[texture(%u)]] parameter declaration for %s", (unsigned)slot[i], name);

        // Walk backwards from `decl` to verify `texture2d<float>` and find the leading comma.
        const char *q = decl;
        while (q > cur && isspace((unsigned char)q[-1])) q--;
        const char *ty_end = q;
        while (q > cur && !isspace((unsigned char)q[-1]) && q[-1] != ',' && q[-1] != '(') q--;
        const char *ty_start = q;
        if (!((size_t)(ty_end - ty_start) == 16 && !memcmp(ty_start, "texture2d<float>", 16)))
            MFF_FAIL("%s has unsupported texture type (%.*s)", name, (int)(ty_end - ty_start), ty_start);

        while (q > cur && isspace((unsigned char)q[-1])) q--;
        if (q == cur || q[-1] != ',')
            MFF_FAIL("%s declaration missing leading comma", name);
        const char *comma = q - 1;

        MffBuf o = {0};
        char repl[64];
        if (!(emitted_att_mask & (1u << att[i]))) {
            snprintf(repl, sizeof repl, ", float4 %s [[color(%u)]]", fbvar, (unsigned)att[i]);
            emitted_att_mask |= 1u << att[i];
        } else {
            repl[0] = 0;  // duplicate attachment: remove parameter
        }
        if (!mff_put(&o, cur, (size_t)(comma - cur)) ||
            !mff_put(&o, repl, strlen(repl)) ||
            !mff_put(&o, attr_end, strlen(attr_end))) {
            free(o.p);
            MFF_FAIL("out of memory");
        }
        free(cur);
        cur = o.p;
        memset(&o, 0, sizeof o);

        // 2. Replace every `tN.sample(...)` with `fb_cK`; refuse any other reference to `tN`.
        const char *s = cur, *copied = cur;
        int ncalls = 0;
        while (*s) {
            if (!mff_ident(*s)) { s++; continue; }
            const char *e = mff_tok_end(s);
            if (mff_tok_is(s, e, name)) {
                const char *dot = mff_ws(e);
                if (*dot == '.') {
                    const char *m = mff_ws(dot + 1);
                    const char *me = mff_tok_end(m);
                    const char *lp = mff_ws(me);
                    if (mff_tok_is(m, me, "sample") && *lp == '(') {
                        const char *rp = mff_match_paren(lp);
                        if (!rp) { free(o.p); MFF_FAIL("%s: unbalanced .sample(", name); }
                        if (mff_has_top_level_int2(lp, rp)) {
                            free(o.p);
                            MFF_FAIL("%s.sample uses explicit int2 offset", name);
                        }
                        if (!mff_put(&o, copied, (size_t)(s - copied)) ||
                            !mff_put(&o, fbvar, strlen(fbvar))) {
                            free(o.p);
                            MFF_FAIL("out of memory");
                        }
                        copied = s = rp + 1;
                        ncalls++;
                        continue;
                    }
                    free(o.p);
                    MFF_FAIL("%s is used with .%.*s() instead of .sample()", name, (int)(me - m), m);
                }
                free(o.p);
                MFF_FAIL("%s is used other than as %s.sample(...)", name, name);
            }
            s = e;
        }
        if (!mff_put(&o, copied, strlen(copied))) { free(o.p); MFF_FAIL("out of memory"); }
        if (!ncalls) { free(o.p); MFF_FAIL("%s is never read with .sample()", name); }
        free(cur);
        cur = o.p;
    }

    return cur;
#undef MFF_FAIL
}
