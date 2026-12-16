// Steam3 wire protocol primitives, protobuf encoder/decoder, text VDF depot parser,
// AES-256 symmetric decryptor, VZip/ZIP chunk decompressor, and manifest parser.
#include "p2_steam_proto.h"
#include <ctype.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <zlib.h>

#if defined(__APPLE__)
#include <CommonCrypto/CommonCryptor.h>
#endif

#if defined(RT_D3D9METAL_STATIC) || defined(P2_HAVE_ZSTD)
extern size_t ZSTD_decompress(void *dst, size_t dstCapacity, const void *src, size_t compressedSize);
extern unsigned ZSTD_isError(size_t code);
#endif

// Self-contained LZMA1 (legacy .lzma / Steam VZip) decoder so iOS builds never
// link Apple's non-public /usr/lib/liblzma.5.dylib (ITMS-90338).
typedef struct {
    const uint8_t *src;
    size_t src_len;
    size_t src_pos;
    uint32_t range;
    uint32_t code;
    int eof_err;
} P2LzmaRangeDec;

static inline void lzma_rc_norm(P2LzmaRangeDec *rc) {
    if (rc->range < 0x01000000u) {
        rc->range <<= 8;
        if (rc->src_pos < rc->src_len) {
            rc->code = (rc->code << 8) | rc->src[rc->src_pos++];
        } else {
            rc->code <<= 8;
            rc->eof_err = 1;
        }
    }
}

static inline uint32_t lzma_rc_bit(P2LzmaRangeDec *rc, uint16_t *prob) {
    uint32_t bound = (rc->range >> 11) * (uint32_t)(*prob);
    if (rc->code < bound) {
        rc->range = bound;
        *prob = (uint16_t)(*prob + ((2048u - (uint32_t)(*prob)) >> 5));
        lzma_rc_norm(rc);
        return 0u;
    }
    rc->range -= bound;
    rc->code -= bound;
    *prob = (uint16_t)(*prob - ((uint32_t)(*prob) >> 5));
    lzma_rc_norm(rc);
    return 1u;
}

static inline uint32_t lzma_rc_direct(P2LzmaRangeDec *rc, int num_bits) {
    uint32_t res = 0;
    for (int i = 0; i < num_bits; ++i) {
        rc->range >>= 1;
        res <<= 1;
        if (rc->code >= rc->range) {
            rc->code -= rc->range;
            res |= 1u;
        }
        lzma_rc_norm(rc);
    }
    return res;
}

static inline uint32_t lzma_rc_bittree(P2LzmaRangeDec *rc, uint16_t *probs, int num_bits) {
    uint32_t m = 1;
    for (int i = 0; i < num_bits; ++i) {
        m = (m << 1) | lzma_rc_bit(rc, &probs[m]);
    }
    return m - (1u << num_bits);
}

static inline uint32_t lzma_rc_bittree_rev(P2LzmaRangeDec *rc, uint16_t *probs, int num_bits) {
    uint32_t m = 1, sym = 0;
    for (int i = 0; i < num_bits; ++i) {
        uint32_t bit = lzma_rc_bit(rc, &probs[m]);
        m = (m << 1) | bit;
        sym |= (bit << i);
    }
    return sym;
}

typedef struct {
    uint16_t choice;
    uint16_t choice2;
    uint16_t low[16][8];
    uint16_t mid[16][8];
    uint16_t high[256];
} P2LzmaLenDec;

static void lzma_len_init(P2LzmaLenDec *ld) {
    ld->choice = 1024;
    ld->choice2 = 1024;
    for (int p = 0; p < 16; ++p) {
        for (int i = 0; i < 8; ++i) {
            ld->low[p][i] = 1024;
            ld->mid[p][i] = 1024;
        }
    }
    for (int i = 0; i < 256; ++i) ld->high[i] = 1024;
}

static uint32_t lzma_len_decode(P2LzmaLenDec *ld, P2LzmaRangeDec *rc, uint32_t pos_state) {
    if (lzma_rc_bit(rc, &ld->choice) == 0u) {
        return lzma_rc_bittree(rc, ld->low[pos_state], 3);
    }
    if (lzma_rc_bit(rc, &ld->choice2) == 0u) {
        return 8u + lzma_rc_bittree(rc, ld->mid[pos_state], 3);
    }
    return 16u + lzma_rc_bittree(rc, ld->high, 8);
}

static int p2_lzma1_decode(const uint8_t props[5], const uint8_t *stream, size_t stream_len,
                           uint8_t *out, size_t out_cap, size_t *out_produced) {
    if (out_cap == 0) {
        *out_produced = 0;
        return 0;
    }
    if (stream_len < 5 || stream[0] != 0) return -1;
    uint8_t d = props[0];
    if (d >= 9 * 5 * 5) return -1;
    uint32_t lc = (uint32_t)(d % 9);
    d = (uint8_t)(d / 9);
    uint32_t lp = (uint32_t)(d % 5);
    uint32_t pb = (uint32_t)(d / 5);
    if (lc + lp > 12) return -1;

    uint32_t dict_size = (uint32_t)props[1] | ((uint32_t)props[2] << 8) |
                         ((uint32_t)props[3] << 16) | ((uint32_t)props[4] << 24);
    if (dict_size < 4096u) dict_size = 4096u;

    size_t lit_count = (size_t)0x300u << (lc + lp);
    uint16_t *lit_probs = malloc(lit_count * sizeof(uint16_t));
    if (!lit_probs) return -1;
    for (size_t i = 0; i < lit_count; ++i) lit_probs[i] = 1024;

    uint16_t is_match[12][16];
    uint16_t is_rep[12], is_rep_g0[12], is_rep_g1[12], is_rep_g2[12];
    uint16_t is_rep0_long[12][16];
    uint16_t pos_slot_probs[4][64];
    uint16_t pos_decoders[128];
    uint16_t pos_align[16];
    for (int s = 0; s < 12; ++s) {
        is_rep[s] = is_rep_g0[s] = is_rep_g1[s] = is_rep_g2[s] = 1024;
        for (int p = 0; p < 16; ++p) {
            is_match[s][p] = 1024;
            is_rep0_long[s][p] = 1024;
        }
    }
    for (int k = 0; k < 4; ++k) {
        for (int i = 0; i < 64; ++i) pos_slot_probs[k][i] = 1024;
    }
    for (int i = 0; i < 128; ++i) pos_decoders[i] = 1024;
    for (int i = 0; i < 16; ++i) pos_align[i] = 1024;

    P2LzmaLenDec len_dec, rep_len_dec;
    lzma_len_init(&len_dec);
    lzma_len_init(&rep_len_dec);

    P2LzmaRangeDec rc;
    rc.src = stream;
    rc.src_len = stream_len;
    rc.src_pos = 5;
    rc.range = 0xFFFFFFFFu;
    rc.code = ((uint32_t)stream[1] << 24) | ((uint32_t)stream[2] << 16) |
              ((uint32_t)stream[3] << 8) | (uint32_t)stream[4];
    rc.eof_err = 0;

    uint32_t pb_mask = (1u << pb) - 1u;
    uint32_t lp_mask = (1u << lp) - 1u;
    uint32_t state = 0;
    uint32_t rep0 = 0, rep1 = 0, rep2 = 0, rep3 = 0;
    size_t out_pos = 0;

    while (out_pos < out_cap) {
        uint32_t pos_state = (uint32_t)out_pos & pb_mask;
        if (lzma_rc_bit(&rc, &is_match[state][pos_state]) == 0u) {
            uint8_t prev = out_pos > 0 ? out[out_pos - 1] : 0;
            uint32_t lit_state = (((uint32_t)out_pos & lp_mask) << lc) | ((uint32_t)prev >> (8u - lc));
            uint16_t *probs = lit_probs + ((size_t)lit_state * 0x300u);
            uint32_t sym = 1;
            if (state >= 7) {
                if ((size_t)rep0 >= out_pos) { free(lit_probs); return -1; }
                uint8_t match_byte = out[out_pos - 1 - rep0];
                do {
                    uint32_t match_bit = (uint32_t)(match_byte >> 7) & 1u;
                    match_byte = (uint8_t)(match_byte << 1);
                    uint32_t bit = lzma_rc_bit(&rc, &probs[((1u + match_bit) << 8) + sym]);
                    sym = (sym << 1) | bit;
                    if (match_bit != bit) break;
                } while (sym < 0x100u);
            }
            while (sym < 0x100u) {
                sym = (sym << 1) | lzma_rc_bit(&rc, &probs[sym]);
            }
            out[out_pos++] = (uint8_t)(sym & 0xffu);
            if (state < 4) state = 0;
            else if (state < 10) state -= 3;
            else state -= 6;
        } else {
            uint32_t len;
            if (lzma_rc_bit(&rc, &is_rep[state]) == 1u) {
                if (lzma_rc_bit(&rc, &is_rep_g0[state]) == 0u) {
                    if (lzma_rc_bit(&rc, &is_rep0_long[state][pos_state]) == 0u) {
                        if ((size_t)rep0 >= out_pos) { free(lit_probs); return -1; }
                        out[out_pos] = out[out_pos - 1 - rep0];
                        out_pos++;
                        state = state < 7 ? 9u : 11u;
                        continue;
                    }
                } else {
                    uint32_t dist;
                    if (lzma_rc_bit(&rc, &is_rep_g1[state]) == 0u) {
                        dist = rep1;
                    } else {
                        if (lzma_rc_bit(&rc, &is_rep_g2[state]) == 0u) {
                            dist = rep2;
                        } else {
                            dist = rep3;
                            rep3 = rep2;
                        }
                        rep2 = rep1;
                    }
                    rep1 = rep0;
                    rep0 = dist;
                }
                len = lzma_len_decode(&rep_len_dec, &rc, pos_state) + 2u;
                state = state < 7 ? 8u : 11u;
            } else {
                rep3 = rep2;
                rep2 = rep1;
                rep1 = rep0;
                len = lzma_len_decode(&len_dec, &rc, pos_state) + 2u;
                state = state < 7 ? 7u : 10u;
                uint32_t len_state = (len - 2u) < 4u ? (len - 2u) : 3u;
                uint32_t pos_slot = lzma_rc_bittree(&rc, pos_slot_probs[len_state], 6);
                if (pos_slot < 4u) {
                    rep0 = pos_slot;
                } else {
                    int num_direct = (int)(pos_slot >> 1) - 1;
                    uint32_t dist = (2u | (pos_slot & 1u)) << num_direct;
                    if (pos_slot < 14u) {
                        dist += lzma_rc_bittree_rev(&rc, &pos_decoders[dist - pos_slot], num_direct);
                    } else {
                        dist += lzma_rc_direct(&rc, num_direct - 4) << 4;
                        dist += lzma_rc_bittree_rev(&rc, pos_align, 4);
                        if (dist == 0xFFFFFFFFu) break; // End-of-stream marker
                    }
                    rep0 = dist;
                }
            }
            if ((size_t)rep0 >= out_pos || rep0 >= dict_size) {
                free(lit_probs);
                return -1;
            }
            for (uint32_t i = 0; i < len && out_pos < out_cap; ++i) {
                out[out_pos] = out[out_pos - 1 - rep0];
                out_pos++;
            }
        }
        if (rc.eof_err) {
            free(lit_probs);
            return -1;
        }
    }

    free(lit_probs);
    *out_produced = out_pos;
    return 0;
}

static uint16_t rd16le(const uint8_t *p) {
    return (uint16_t)p[0] | ((uint16_t)p[1] << 8);
}

static uint32_t rd32le(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static uint64_t rd64le(const uint8_t *p) {
    return (uint64_t)rd32le(p) | ((uint64_t)rd32le(p + 4) << 32);
}

// ---- Growable buffer & Protobuf writer ----

void p2_pb_init(P2PbBuf *b) { memset(b, 0, sizeof(*b)); }

void p2_pb_free(P2PbBuf *b) {
    free(b->data);
    memset(b, 0, sizeof(*b));
}

static int pb_grow(P2PbBuf *b, size_t need) {
    if (b->oom) return -1;
    if (b->len + need <= b->cap) return 0;
    size_t nc = b->cap ? b->cap * 2 : 128;
    while (nc < b->len + need) nc *= 2;
    uint8_t *nd = realloc(b->data, nc);
    if (!nd) { b->oom = 1; return -1; }
    b->data = nd;
    b->cap = nc;
    return 0;
}

void p2_pb_write_raw(P2PbBuf *b, const void *src, size_t n) {
    if (!n || pb_grow(b, n)) return;
    memcpy(b->data + b->len, src, n);
    b->len += n;
}

void p2_pb_write_u32le(P2PbBuf *b, uint32_t v) {
    uint8_t tmp[4] = {
        (uint8_t)(v & 0xffu), (uint8_t)((v >> 8) & 0xffu),
        (uint8_t)((v >> 16) & 0xffu), (uint8_t)((v >> 24) & 0xffu)
    };
    p2_pb_write_raw(b, tmp, 4);
}

void p2_pb_write_u64le(P2PbBuf *b, uint64_t v) {
    p2_pb_write_u32le(b, (uint32_t)(v & 0xffffffffu));
    p2_pb_write_u32le(b, (uint32_t)(v >> 32));
}

void p2_pb_write_varint(P2PbBuf *b, uint64_t v) {
    uint8_t tmp[10];
    size_t n = 0;
    do {
        uint8_t byte = (uint8_t)(v & 0x7fu);
        v >>= 7;
        if (v) byte |= 0x80u;
        tmp[n++] = byte;
    } while (v && n < sizeof(tmp));
    p2_pb_write_raw(b, tmp, n);
}

void p2_pb_field_varint(P2PbBuf *b, uint32_t field, uint64_t v) {
    p2_pb_write_varint(b, ((uint64_t)field << 3) | 0u);
    p2_pb_write_varint(b, v);
}

void p2_pb_field_fixed64(P2PbBuf *b, uint32_t field, uint64_t v) {
    p2_pb_write_varint(b, ((uint64_t)field << 3) | 1u);
    p2_pb_write_u64le(b, v);
}

void p2_pb_field_bytes(P2PbBuf *b, uint32_t field, const void *data, size_t len) {
    p2_pb_write_varint(b, ((uint64_t)field << 3) | 2u);
    p2_pb_write_varint(b, (uint64_t)len);
    p2_pb_write_raw(b, data, len);
}

void p2_pb_field_string(P2PbBuf *b, uint32_t field, const char *s) {
    if (!s) s = "";
    p2_pb_field_bytes(b, field, s, strlen(s));
}

// ---- Protobuf reader ----

void p2_pb_reader_init(P2PbReader *r, const uint8_t *data, size_t len) {
    r->p = data;
    r->end = data ? data + len : NULL;
}

static int read_varint(P2PbReader *r, uint64_t *out) {
    uint64_t v = 0;
    unsigned shift = 0;
    while (r->p < r->end && shift < 64) {
        uint8_t b = *r->p++;
        v |= (uint64_t)(b & 0x7fu) << shift;
        if (!(b & 0x80u)) { *out = v; return 1; }
        shift += 7;
    }
    return 0;
}

int p2_pb_next(P2PbReader *r, P2PbField *out) {
    if (!r->p || r->p >= r->end) return 0;
    uint64_t tag = 0;
    if (!read_varint(r, &tag)) return -1;
    memset(out, 0, sizeof(*out));
    out->field = (uint32_t)(tag >> 3);
    out->wire = (uint32_t)(tag & 7u);
    if (out->wire == 0) {
        if (!read_varint(r, &out->varint)) return -1;
    } else if (out->wire == 1) {
        if ((size_t)(r->end - r->p) < 8) return -1;
        out->varint = rd64le(r->p);
        r->p += 8;
    } else if (out->wire == 2) {
        uint64_t l = 0;
        if (!read_varint(r, &l) || l > (uint64_t)(r->end - r->p)) return -1;
        out->bytes = r->p;
        out->len = (size_t)l;
        r->p += (size_t)l;
    } else if (out->wire == 5) {
        if ((size_t)(r->end - r->p) < 4) return -1;
        out->varint = rd32le(r->p);
        r->p += 4;
    } else {
        return -1;
    }
    return 1;
}

// ---- Steam CM packet framing ----

int p2_steam_pack_msg(P2PbBuf *out, uint32_t emsg, uint64_t steamid, int32_t sessionid,
                      uint64_t jobid_source, const char *target_job_name,
                      const uint8_t *body, size_t body_len) {
    P2PbBuf hdr;
    p2_pb_init(&hdr);
    if (steamid) p2_pb_field_fixed64(&hdr, 1, steamid);
    if (sessionid) p2_pb_field_varint(&hdr, 2, (uint64_t)(uint32_t)sessionid);
    if (jobid_source) p2_pb_field_fixed64(&hdr, 10, jobid_source);
    if (target_job_name && *target_job_name) p2_pb_field_string(&hdr, 12, target_job_name);
    if (hdr.oom) { p2_pb_free(&hdr); return -1; }

    p2_pb_write_u32le(out, emsg | P2_STEAM_PROTO_MASK);
    p2_pb_write_u32le(out, (uint32_t)hdr.len);
    p2_pb_write_raw(out, hdr.data, hdr.len);
    if (body && body_len) p2_pb_write_raw(out, body, body_len);
    p2_pb_free(&hdr);
    return out->oom ? -1 : 0;
}

int p2_steam_unpack_msg(const uint8_t *raw, size_t raw_len, P2SteamPacket *out) {
    memset(out, 0, sizeof(*out));
    if (!raw || raw_len < 8) return -1;
    uint32_t raw_emsg = rd32le(raw);
    out->is_proto = (raw_emsg & P2_STEAM_PROTO_MASK) != 0;
    out->emsg = raw_emsg & ~P2_STEAM_PROTO_MASK;
    if (!out->is_proto) {
        // Non-proto extended header: skip 4-byte emsg + 32-byte extended header if present
        out->body = raw + 4;
        out->body_len = raw_len - 4;
        return 0;
    }
    uint32_t hdr_len = rd32le(raw + 4);
    if (8u + (size_t)hdr_len > raw_len) return -1;
    P2PbReader r;
    p2_pb_reader_init(&r, raw + 8, hdr_len);
    P2PbField f;
    int st;
    while ((st = p2_pb_next(&r, &f)) > 0) {
        if (f.field == 1 && f.wire == 1) out->steamid = f.varint;
        else if (f.field == 2 && f.wire == 0) out->sessionid = (int32_t)f.varint;
        else if (f.field == 10 && f.wire == 1) out->jobid_source = f.varint;
        else if (f.field == 11 && f.wire == 1) out->jobid_target = f.varint;
        else if (f.field == 12 && f.wire == 2) {
            size_t n = f.len < sizeof(out->target_job_name) - 1 ? f.len : sizeof(out->target_job_name) - 1;
            memcpy(out->target_job_name, f.bytes, n);
            out->target_job_name[n] = '\0';
        } else if (f.field == 13 && f.wire == 0) out->eresult = (int32_t)f.varint;
    }
    if (st < 0) return -1;
    out->body = raw + 8 + hdr_len;
    out->body_len = raw_len - (8 + hdr_len);
    return 0;
}

static int gunzip_buf(const uint8_t *in, size_t in_len, size_t hint_out, uint8_t **out_buf, size_t *out_len) {
    z_stream zs;
    memset(&zs, 0, sizeof(zs));
    if (inflateInit2(&zs, 16 + MAX_WBITS) != Z_OK) return -1;
    size_t cap = hint_out > 256 ? hint_out + 64 : (in_len * 4 + 256);
    uint8_t *buf = malloc(cap);
    if (!buf) { inflateEnd(&zs); return -1; }
    zs.next_in = (Bytef *)in;
    zs.avail_in = (uInt)in_len;
    for (;;) {
        if (zs.total_out >= cap) {
            size_t nc = cap * 2;
            uint8_t *nb = realloc(buf, nc);
            if (!nb) { free(buf); inflateEnd(&zs); return -1; }
            buf = nb;
            cap = nc;
        }
        zs.next_out = buf + zs.total_out;
        zs.avail_out = (uInt)(cap - zs.total_out);
        int rc = inflate(&zs, Z_NO_FLUSH);
        if (rc == Z_STREAM_END) break;
        if (rc != Z_OK) { free(buf); inflateEnd(&zs); return -1; }
    }
    *out_buf = buf;
    *out_len = (size_t)zs.total_out;
    inflateEnd(&zs);
    return 0;
}

int p2_steam_unpack_multi(const uint8_t *body, size_t body_len, p2_steam_packet_cb cb, void *ctx) {
    uint32_t size_unzipped = 0;
    const uint8_t *payload = NULL;
    size_t payload_len = 0;
    P2PbReader r;
    p2_pb_reader_init(&r, body, body_len);
    P2PbField f;
    int st;
    while ((st = p2_pb_next(&r, &f)) > 0) {
        if (f.field == 1 && f.wire == 0) size_unzipped = (uint32_t)f.varint;
        else if (f.field == 2 && f.wire == 2) { payload = f.bytes; payload_len = f.len; }
    }
    if (st < 0 || !payload) return -1;

    uint8_t *heap_buf = NULL;
    const uint8_t *buf = payload;
    size_t len = payload_len;
    if (size_unzipped > 0) {
        if (gunzip_buf(payload, payload_len, size_unzipped, &heap_buf, &len) != 0) return -1;
        buf = heap_buf;
    }

    size_t pos = 0;
    while (pos + 4 <= len) {
        uint32_t sub_len = rd32le(buf + pos);
        pos += 4;
        if (sub_len == 0 || pos + sub_len > len) break;
        if (cb) cb(ctx, buf + pos, sub_len);
        pos += sub_len;
    }
    free(heap_buf);
    return 0;
}

// ---- ASN.1 DER RSAPublicKey builder ----

static int hex_val(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

static int hex_to_bytes(const char *hex, uint8_t **out, size_t *out_len) {
    if (!hex || !*hex) return -1;
    size_t slen = strlen(hex);
    size_t nbytes = (slen + 1) / 2;
    uint8_t *buf = malloc(nbytes);
    if (!buf) return -1;
    size_t si = 0, di = 0;
    if (slen & 1) {
        int hi = hex_val(hex[si++]);
        if (hi < 0) { free(buf); return -1; }
        buf[di++] = (uint8_t)hi;
    }
    while (si < slen) {
        int hi = hex_val(hex[si++]);
        int lo = hex_val(hex[si++]);
        if (hi < 0 || lo < 0) { free(buf); return -1; }
        buf[di++] = (uint8_t)((hi << 4) | lo);
    }
    *out = buf;
    *out_len = di;
    return 0;
}

static void der_write_len(P2PbBuf *b, size_t len) {
    if (len < 0x80) {
        uint8_t c = (uint8_t)len;
        p2_pb_write_raw(b, &c, 1);
    } else if (len < 0x100) {
        uint8_t tmp[2] = {0x81, (uint8_t)len};
        p2_pb_write_raw(b, tmp, 2);
    } else {
        uint8_t tmp[3] = {0x82, (uint8_t)(len >> 8), (uint8_t)(len & 0xffu)};
        p2_pb_write_raw(b, tmp, 3);
    }
}

static void der_write_integer(P2PbBuf *b, const uint8_t *bytes, size_t len) {
    while (len > 1 && bytes[0] == 0) { bytes++; len--; }
    int pad = (len > 0 && (bytes[0] & 0x80u)) ? 1 : 0;
    uint8_t tag = 0x02;
    p2_pb_write_raw(b, &tag, 1);
    der_write_len(b, len + (size_t)pad);
    if (pad) { uint8_t z = 0; p2_pb_write_raw(b, &z, 1); }
    p2_pb_write_raw(b, bytes, len);
}

int p2_steam_build_rsa_der(const char *mod_hex, const char *exp_hex, P2PbBuf *out_der) {
    uint8_t *mod = NULL, *exp = NULL;
    size_t mod_len = 0, exp_len = 0;
    if (hex_to_bytes(mod_hex, &mod, &mod_len) != 0 || hex_to_bytes(exp_hex, &exp, &exp_len) != 0) {
        free(mod); free(exp);
        return -1;
    }
    P2PbBuf body;
    p2_pb_init(&body);
    der_write_integer(&body, mod, mod_len);
    der_write_integer(&body, exp, exp_len);
    free(mod); free(exp);
    if (body.oom) { p2_pb_free(&body); return -1; }

    uint8_t seq_tag = 0x30;
    p2_pb_write_raw(out_der, &seq_tag, 1);
    der_write_len(out_der, body.len);
    p2_pb_write_raw(out_der, body.data, body.len);
    p2_pb_free(&body);
    return out_der->oom ? -1 : 0;
}

// ---- IAuthenticationService protobuf encoders ----

int p2_steam_encode_begin_auth_credentials(const char *account_name,
                                           const char *encrypted_password_b64,
                                           uint64_t encryption_timestamp,
                                           P2PbBuf *out) {
    P2PbBuf dev;
    p2_pb_init(&dev);
    p2_pb_field_string(&dev, 1, "Portal 2 iOS");
    p2_pb_field_varint(&dev, 2, 1);   // k_EAuthTokenPlatformType_SteamClient
    p2_pb_field_varint(&dev, 3, 20);  // EOSType

    p2_pb_field_string(out, 1, "Portal 2 iOS"); // device_friendly_name (deprecated compat)
    p2_pb_field_string(out, 2, account_name);
    p2_pb_field_string(out, 3, encrypted_password_b64);
    p2_pb_field_varint(out, 4, encryption_timestamp);
    p2_pb_field_varint(out, 5, 1);    // remember_login = true
    p2_pb_field_varint(out, 6, 1);    // platform_type = k_EAuthTokenPlatformType_SteamClient
    p2_pb_field_varint(out, 7, 1);    // persistence = k_ESessionPersistence_Persistent
    p2_pb_field_string(out, 8, "Client");
    p2_pb_field_bytes(out, 9, dev.data, dev.len);
    p2_pb_free(&dev);
    return out->oom ? -1 : 0;
}

int p2_steam_encode_begin_auth_qr(P2PbBuf *out) {
    P2PbBuf dev;
    p2_pb_init(&dev);
    p2_pb_field_string(&dev, 1, "Portal 2 iOS");
    p2_pb_field_varint(&dev, 2, 1);   // k_EAuthTokenPlatformType_SteamClient
    p2_pb_field_varint(&dev, 3, 20);  // EOSType

    p2_pb_field_string(out, 1, "Portal 2 iOS");
    p2_pb_field_varint(out, 2, 1);    // platform_type = k_EAuthTokenPlatformType_SteamClient
    p2_pb_field_bytes(out, 3, dev.data, dev.len);
    p2_pb_field_string(out, 4, "Client");
    p2_pb_free(&dev);
    return out->oom ? -1 : 0;
}

int p2_steam_encode_update_guard_code(uint64_t client_id, uint64_t steamid,
                                      const char *code, int32_t code_type,
                                      P2PbBuf *out) {
    p2_pb_field_varint(out, 1, client_id);
    p2_pb_field_fixed64(out, 2, steamid);
    p2_pb_field_string(out, 3, code);
    p2_pb_field_varint(out, 4, (uint64_t)(uint32_t)code_type);
    return out->oom ? -1 : 0;
}

int p2_steam_encode_poll_auth_status(uint64_t client_id, const uint8_t *request_id,
                                     size_t request_id_len, P2PbBuf *out) {
    p2_pb_field_varint(out, 1, client_id);
    p2_pb_field_bytes(out, 2, request_id, request_id_len);
    return out->oom ? -1 : 0;
}

// ---- Base64 ----

static const char kB64[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

int p2_b64_encode(const uint8_t *in, size_t in_len, char *out, size_t out_cap) {
    size_t need = 4 * ((in_len + 2) / 3) + 1;
    if (out_cap < need) return -1;
    size_t i = 0, o = 0;
    while (i < in_len) {
        uint32_t a = in[i++];
        uint32_t b = i < in_len ? in[i++] : 0;
        uint32_t c = i < in_len ? in[i++] : 0;
        uint32_t triple = (a << 16) | (b << 8) | c;
        out[o++] = kB64[(triple >> 18) & 0x3fu];
        out[o++] = kB64[(triple >> 12) & 0x3fu];
        out[o++] = kB64[(triple >> 6) & 0x3fu];
        out[o++] = kB64[triple & 0x3fu];
    }
    size_t rem = in_len % 3;
    if (rem == 1) { out[o - 1] = '='; out[o - 2] = '='; }
    else if (rem == 2) { out[o - 1] = '='; }
    out[o] = '\0';
    return (int)o;
}

static int b64_val(unsigned char c) {
    if (c >= 'A' && c <= 'Z') return c - 'A';
    if (c >= 'a' && c <= 'z') return c - 'a' + 26;
    if (c >= '0' && c <= '9') return c - '0' + 52;
    if (c == '+' || c == '-') return 62;
    if (c == '/' || c == '_') return 63;
    return -1;
}

int p2_b64_decode(const char *in, size_t in_len, uint8_t *out, size_t out_cap, size_t *out_len) {
    size_t o = 0;
    uint32_t buf = 0;
    int bits = 0;
    for (size_t i = 0; i < in_len; ++i) {
        unsigned char ch = (unsigned char)in[i];
        if (ch == '=' || isspace(ch)) continue;
        int v = b64_val(ch);
        if (v < 0) return -1;
        buf = (buf << 6) | (uint32_t)v;
        bits += 6;
        if (bits >= 8) {
            bits -= 8;
            if (o >= out_cap) return -1;
            out[o++] = (uint8_t)((buf >> bits) & 0xffu);
        }
    }
    if (out_len) *out_len = o;
    return 0;
}

// ---- Steam symmetric AES-256 decrypt ----

int p2_steam_symmetric_decrypt(const uint8_t *in, size_t in_len,
                               const uint8_t key[32],
                               uint8_t **out_buf, size_t *out_len) {
    if (!in || in_len < 32 || (in_len % 16) != 0 || !key) return -1;
#if defined(__APPLE__)
    uint8_t iv[16];
    size_t iv_out = 0;
    CCCryptorStatus st = CCCrypt(kCCDecrypt, kCCAlgorithmAES, kCCOptionECBMode,
                                 key, 32, NULL, in, 16, iv, sizeof(iv), &iv_out);
    if (st != kCCSuccess || iv_out != 16) return -1;
    size_t cipher_len = in_len - 16;
    uint8_t *plain = malloc(cipher_len + 16);
    if (!plain) return -1;
    size_t plain_len = 0;
    st = CCCrypt(kCCDecrypt, kCCAlgorithmAES, kCCOptionPKCS7Padding,
                 key, 32, iv, in + 16, cipher_len, plain, cipher_len + 16, &plain_len);
    if (st != kCCSuccess) { free(plain); return -1; }
    *out_buf = plain;
    *out_len = plain_len;
    return 0;
#else
    (void)out_buf; (void)out_len;
    return -1;
#endif
}

// ---- ZIP & VZip (LZMA1) chunk decompression ----

int p2_steam_unzip_first_entry(const uint8_t *zip, size_t zip_len,
                               uint8_t **out_buf, size_t *out_len) {
    if (!zip || zip_len < 30 || zip[0] != 'P' || zip[1] != 'K' || zip[2] != 3 || zip[3] != 4) {
        return -1;
    }
    uint16_t method = rd16le(zip + 8);
    uint32_t comp_sz = rd32le(zip + 18);
    uint32_t uncomp_sz = rd32le(zip + 22);
    uint16_t name_len = rd16le(zip + 26);
    uint16_t extra_len = rd16le(zip + 28);
    size_t data_off = 30u + (size_t)name_len + (size_t)extra_len;
    if (data_off > zip_len) return -1;
    size_t avail = zip_len - data_off;
    // Handle data descriptor (bit 3): comp_sz may be 0 in local header
    size_t src_len = (comp_sz > 0 && comp_sz <= avail) ? comp_sz : avail;

    if (method == 0) {
        uint8_t *buf = malloc(src_len ? src_len : 1);
        if (!buf) return -1;
        memcpy(buf, zip + data_off, src_len);
        *out_buf = buf;
        *out_len = src_len;
        return 0;
    }
    if (method != 8) return -1;

    z_stream zs;
    memset(&zs, 0, sizeof(zs));
    if (inflateInit2(&zs, -MAX_WBITS) != Z_OK) return -1;
    size_t cap = uncomp_sz > 0 ? (size_t)uncomp_sz + 64 : (src_len * 4 + 1024);
    uint8_t *buf = malloc(cap);
    if (!buf) { inflateEnd(&zs); return -1; }
    zs.next_in = (Bytef *)(zip + data_off);
    zs.avail_in = (uInt)src_len;
    for (;;) {
        if (zs.total_out >= cap) {
            size_t nc = cap * 2;
            uint8_t *nb = realloc(buf, nc);
            if (!nb) { free(buf); inflateEnd(&zs); return -1; }
            buf = nb;
            cap = nc;
        }
        zs.next_out = buf + zs.total_out;
        zs.avail_out = (uInt)(cap - zs.total_out);
        int rc = inflate(&zs, Z_NO_FLUSH);
        if (rc == Z_STREAM_END) break;
        if (rc != Z_OK) { free(buf); inflateEnd(&zs); return -1; }
    }
    *out_buf = buf;
    *out_len = (size_t)zs.total_out;
    inflateEnd(&zs);
    return 0;
}

static int decompress_vzip(const uint8_t *in, size_t in_len, uint32_t expected_hint,
                           uint8_t **out_buf, size_t *out_len) {
    // VZip: 'V','Z','a' (3B) + timestamp (4B) + LZMA props (5B) + stream + crc32 (4B) + size (4B) + 'z','v' (2B)
    if (in_len < 22 || in[0] != 'V' || in[1] != 'Z' || in[2] != 'a') return -1;
    if (in[in_len - 2] != 'z' || in[in_len - 1] != 'v') return -1;
    uint32_t footer_crc = rd32le(in + in_len - 10);
    uint32_t uncomp_sz = rd32le(in + in_len - 6);
    if (uncomp_sz == 0) uncomp_sz = expected_hint;
    if (uncomp_sz > 64u * 1024u * 1024u) return -1;

    const uint8_t *props = in + 7;
    const uint8_t *stream = in + 12;
    size_t stream_len = in_len - 22;

    uint8_t *out = malloc(uncomp_sz ? uncomp_sz : 1);
    if (!out) return -1;

    size_t produced = 0;
    if (p2_lzma1_decode(props, stream, stream_len, out, uncomp_sz, &produced) != 0 ||
        produced != uncomp_sz) {
        free(out);
        return -1;
    }
    uint32_t calc_crc = (uint32_t)crc32(0, out, (uInt)produced);
    if (footer_crc != 0 && calc_crc != footer_crc) {
        free(out);
        return -1;
    }
    *out_buf = out;
    *out_len = produced;
    return 0;
}

#if defined(RT_D3D9METAL_STATIC) || defined(P2_HAVE_ZSTD)
static int decompress_vzstd(const uint8_t *in, size_t in_len, uint32_t expected_hint,
                            uint8_t **out_buf, size_t *out_len) {
    // VZstd (SteamKit2 VZstdUtil):
    //   Header (8B): 'V','S','Z','a' (4B) + crc32 (4B)
    //   Payload: standard Zstandard frame
    //   Footer (15B): crc32 (4B) + sizeDecompressed (4B) + reserved (4B) + 'z','s','v' (3B)
    if (in_len < 23 || in[0] != 'V' || in[1] != 'S' || in[2] != 'Z' || in[3] != 'a') return -1;
    if (in[in_len - 3] != 'z' || in[in_len - 2] != 's' || in[in_len - 1] != 'v') return -1;
    uint32_t footer_crc = rd32le(in + in_len - 15);
    uint32_t uncomp_sz = rd32le(in + in_len - 11);
    if (uncomp_sz == 0) uncomp_sz = expected_hint;
    if (uncomp_sz > 64u * 1024u * 1024u) return -1;

    uint8_t *out = malloc(uncomp_sz ? uncomp_sz : 1);
    if (!out) return -1;
    size_t produced = ZSTD_decompress(out, uncomp_sz, in + 8, in_len - 23);
    if (ZSTD_isError(produced)) {
        free(out);
        return -1;
    }
    uint32_t calc_crc = (uint32_t)crc32(0, out, (uInt)produced);
    if (footer_crc != 0 && calc_crc != footer_crc) {
        free(out);
        return -1;
    }
    *out_buf = out;
    *out_len = produced;
    return 0;
}

static int decompress_raw_zstd(const uint8_t *in, size_t in_len, uint32_t expected_hint,
                               uint8_t **out_buf, size_t *out_len) {
    if (!expected_hint || expected_hint > 64u * 1024u * 1024u) return -1;
    uint8_t *out = malloc(expected_hint);
    if (!out) return -1;
    size_t produced = ZSTD_decompress(out, expected_hint, in, in_len);
    if (ZSTD_isError(produced)) {
        free(out);
        return -1;
    }
    *out_buf = out;
    *out_len = produced;
    return 0;
}
#endif

int p2_steam_decompress_chunk(const uint8_t *in, size_t in_len,
                              uint32_t expected_uncompressed,
                              uint8_t **out_buf, size_t *out_len) {
    if (!in || in_len < 4) return -1;
    if (in[0] == 'P' && in[1] == 'K' && in[2] == 3 && in[3] == 4) {
        return p2_steam_unzip_first_entry(in, in_len, out_buf, out_len);
    }
    if (in[0] == 'V' && in[1] == 'Z') {
        return decompress_vzip(in, in_len, expected_uncompressed, out_buf, out_len);
    }
#if defined(RT_D3D9METAL_STATIC) || defined(P2_HAVE_ZSTD)
    if (in[0] == 'V' && in[1] == 'S' && in[2] == 'Z' && in[3] == 'a') {
        return decompress_vzstd(in, in_len, expected_uncompressed, out_buf, out_len);
    }
    if (in[0] == 0x28 && in[1] == 0xB5 && in[2] == 0x2F && in[3] == 0xFD) {
        return decompress_raw_zstd(in, in_len, expected_uncompressed, out_buf, out_len);
    }
#endif
    // Fallback for small uncompressed chunks stored verbatim
    if (expected_uncompressed > 0 && in_len == expected_uncompressed) {
        uint8_t *out = malloc(in_len);
        if (!out) return -1;
        memcpy(out, in, in_len);
        *out_buf = out;
        *out_len = in_len;
        return 0;
    }
    return -1;
}

// ---- Steam AppInfo text VDF parser for depots ----

typedef struct {
    const char *p;
    const char *end;
} VdfCursor;

static void vdf_skip_ws(VdfCursor *c) {
    while (c->p < c->end) {
        if (*c->p == '/' && c->p + 1 < c->end && c->p[1] == '/') {
            while (c->p < c->end && *c->p != '\n') c->p++;
        } else if (isspace((unsigned char)*c->p)) {
            c->p++;
        } else {
            break;
        }
    }
}

static int vdf_next_token(VdfCursor *c, char *out, size_t cap, int *is_brace) {
    vdf_skip_ws(c);
    if (c->p >= c->end) return 0;
    if (*c->p == '{' || *c->p == '}') {
        if (is_brace) *is_brace = *c->p;
        if (cap >= 2) { out[0] = *c->p; out[1] = '\0'; }
        c->p++;
        return 1;
    }
    if (is_brace) *is_brace = 0;
    size_t n = 0;
    if (*c->p == '"') {
        c->p++;
        while (c->p < c->end && *c->p != '"') {
            char ch = *c->p++;
            if (ch == '\\' && c->p < c->end) ch = *c->p++;
            if (n + 1 < cap) out[n++] = ch;
        }
        if (c->p < c->end && *c->p == '"') c->p++;
    } else {
        while (c->p < c->end && !isspace((unsigned char)*c->p) && *c->p != '{' && *c->p != '}') {
            if (n + 1 < cap) out[n++] = *c->p;
            c->p++;
        }
    }
    if (cap) out[n] = '\0';
    return 1;
}

static int is_all_digits(const char *s) {
    if (!s || !*s) return 0;
    for (; *s; ++s) if (!isdigit((unsigned char)*s)) return 0;
    return 1;
}

int p2_steam_parse_app_depots(const char *vdf_text, size_t vdf_len,
                              P2SteamDepotInfo *out_depots, size_t max_depots,
                              size_t *out_count) {
    if (out_count) *out_count = 0;
    if (!vdf_text || !vdf_len || !out_depots || !max_depots) return -1;

    VdfCursor cur = {vdf_text, vdf_text + vdf_len};
    char stack[16][64];
    int depth = 0;
    P2SteamDepotInfo current;
    int in_depot = 0;
    int depot_depth = -1;
    size_t count = 0;

    char tok[256], val[256];
    int brace = 0;
    while (vdf_next_token(&cur, tok, sizeof(tok), &brace)) {
        if (brace == '}') {
            if (in_depot && depth == depot_depth) {
                // Evaluate whether this depot belongs in iOS download set:
                // 1. Must have a valid public manifest GID.
                // 2. Skip Windows-only / macOS-only depots.
                // 3. Skip non-English language packs (keep empty language or "english").
                int lang_ok = !current.language[0] || !strcasecmp(current.language, "english");
                int os_linux = strstr(current.oslist, "linux") != NULL;
                int os_common = !current.oslist[0];
                if (current.manifest_gid != 0 && lang_ok && !current.low_violence && (os_linux || os_common)) {
                    current.is_linux = os_linux ? 1 : 0;
                    if (count < max_depots) out_depots[count++] = current;
                }
                in_depot = 0;
                depot_depth = -1;
            }
            if (depth > 0) depth--;
            continue;
        }
        if (brace == '{') {
            if (depth < 16) snprintf(stack[depth], sizeof(stack[depth]), "%s", "");
            depth++;
            continue;
        }

        // Key token: peek next token to see if it starts a sub-block '{' or is a scalar value
        VdfCursor save = cur;
        int next_brace = 0;
        if (!vdf_next_token(&cur, val, sizeof(val), &next_brace)) break;
        if (next_brace == '{') {
            if (depth < 16) snprintf(stack[depth], sizeof(stack[depth]), "%s", tok);
            depth++;
            // Detect `<root> -> depots -> <numeric_depot_id> {`
            if (depth >= 2 && !strcasecmp(stack[depth - 2], "depots") && is_all_digits(tok)) {
                memset(&current, 0, sizeof(current));
                current.depot_id = (uint32_t)strtoul(tok, NULL, 10);
                in_depot = 1;
                depot_depth = depth;
            }
        } else if (next_brace == '}') {
            cur = save; // unexpected, let loop handle '}'
        } else if (in_depot) {
            const char *parent = depth >= 1 ? stack[depth - 1] : "";
            const char *grand = depth >= 2 ? stack[depth - 2] : "";
            if (!strcasecmp(parent, "config")) {
                if (!strcasecmp(tok, "oslist")) snprintf(current.oslist, sizeof(current.oslist), "%s", val);
                else if (!strcasecmp(tok, "language")) snprintf(current.language, sizeof(current.language), "%s", val);
                else if (!strcasecmp(tok, "lowviolence") && !strcmp(val, "1")) current.low_violence = 1;
            } else if (!strcasecmp(parent, "public") && !strcasecmp(grand, "manifests")) {
                if (!strcasecmp(tok, "gid")) current.manifest_gid = strtoull(val, NULL, 10);
                else if (!strcasecmp(tok, "size")) current.maxsize = strtoull(val, NULL, 10);
            } else if (!strcasecmp(parent, "manifests") && !strcasecmp(tok, "public")) {
                // Legacy flat manifest format: "public" "<gid>"
                current.manifest_gid = strtoull(val, NULL, 10);
            } else if (depth == depot_depth && !strcasecmp(tok, "maxsize")) {
                current.maxsize = strtoull(val, NULL, 10);
            }
        }
    }
    if (out_count) *out_count = count;
    return count > 0 ? 0 : -1;
}

// ---- Manifest payload parser (ContentManifestPayload, magic 0x71F617D0) ----

static char *sanitize_rel_path(const char *raw) {
    if (!raw || !*raw) return NULL;
    size_t n = strlen(raw);
    char *out = malloc(n + 1);
    if (!out) return NULL;
    size_t o = 0;
    for (size_t i = 0; i < n; ++i) {
        char c = raw[i] == '\\' ? '/' : raw[i];
        if (c == '/' && (o == 0 || out[o - 1] == '/')) continue;
        out[o++] = c;
    }
    while (o > 0 && out[o - 1] == '/') o--;
    out[o] = '\0';
    // Reject path traversal
    if (!o || strstr(out, "..") != NULL) { free(out); return NULL; }
    return out;
}

static int parse_chunk_msg(const uint8_t *data, size_t len, P2ManifestChunk *out) {
    memset(out, 0, sizeof(*out));
    P2PbReader r;
    p2_pb_reader_init(&r, data, len);
    P2PbField f;
    int st;
    while ((st = p2_pb_next(&r, &f)) > 0) {
        if (f.field == 1 && f.wire == 2 && f.len == 20) memcpy(out->sha, f.bytes, 20);
        else if (f.field == 2 && f.wire == 5) out->crc = (uint32_t)f.varint;
        else if (f.field == 3 && f.wire == 0) out->offset = f.varint;
        else if (f.field == 4 && f.wire == 0) out->cb_original = (uint32_t)f.varint;
        else if (f.field == 5 && f.wire == 0) out->cb_compressed = (uint32_t)f.varint;
    }
    return st < 0 ? -1 : 0;
}

static int parse_file_mapping(const uint8_t *data, size_t len, const uint8_t depot_key[32],
                              P2ManifestFile *out) {
    memset(out, 0, sizeof(*out));
    char *raw_name = NULL;
    size_t chunk_cap = 0;

    P2PbReader r;
    p2_pb_reader_init(&r, data, len);
    P2PbField f;
    int st;
    while ((st = p2_pb_next(&r, &f)) > 0) {
        if (f.field == 1 && f.wire == 2) {
            free(raw_name);
            raw_name = malloc(f.len + 1);
            if (!raw_name) return -1;
            memcpy(raw_name, f.bytes, f.len);
            raw_name[f.len] = '\0';
        } else if (f.field == 2 && f.wire == 0) {
            out->size = f.varint;
        } else if (f.field == 3 && f.wire == 0) {
            out->flags = (uint32_t)f.varint;
        } else if (f.field == 5 && f.wire == 2 && f.len == 20) {
            memcpy(out->sha_content, f.bytes, 20);
        } else if (f.field == 6 && f.wire == 2) {
            if (out->chunk_count == chunk_cap) {
                size_t nc = chunk_cap ? chunk_cap * 2 : 4;
                P2ManifestChunk *arr = realloc(out->chunks, nc * sizeof(*arr));
                if (!arr) { free(raw_name); free(out->chunks); return -1; }
                out->chunks = arr;
                chunk_cap = nc;
            }
            if (parse_chunk_msg(f.bytes, f.len, &out->chunks[out->chunk_count]) != 0) {
                free(raw_name); free(out->chunks); return -1;
            }
            out->chunk_count++;
        }
    }
    if (st < 0 || !raw_name) { free(raw_name); free(out->chunks); return -1; }

    // If depot_key is provided and filename looks encrypted (base64 -> AES-256), decrypt it.
    if (depot_key) {
        size_t slen = strlen(raw_name);
        uint8_t *enc = malloc(slen + 16);
        size_t enc_len = 0;
        if (enc && p2_b64_decode(raw_name, slen, enc, slen + 16, &enc_len) == 0 &&
            enc_len >= 32 && (enc_len % 16) == 0) {
            uint8_t *dec = NULL;
            size_t dec_len = 0;
            if (p2_steam_symmetric_decrypt(enc, enc_len, depot_key, &dec, &dec_len) == 0) {
                // Trim trailing NULs
                while (dec_len > 0 && dec[dec_len - 1] == 0) dec_len--;
                char *dec_str = malloc(dec_len + 1);
                if (dec_str) {
                    memcpy(dec_str, dec, dec_len);
                    dec_str[dec_len] = '\0';
                    free(raw_name);
                    raw_name = dec_str;
                }
                free(dec);
            }
        }
        free(enc);
    }

    out->path = sanitize_rel_path(raw_name);
    free(raw_name);
    if (!out->path) { free(out->chunks); return -1; }
    return 0;
}

int p2_steam_parse_manifest(const uint8_t *raw, size_t raw_len,
                            const uint8_t depot_key[32],
                            P2SteamManifest *out) {
    memset(out, 0, sizeof(*out));
    if (!raw || raw_len < 8) return -1;

    uint8_t *unzipped = NULL;
    const uint8_t *buf = raw;
    size_t len = raw_len;
    if (raw[0] == 'P' && raw[1] == 'K' && raw[2] == 3 && raw[3] == 4) {
        if (p2_steam_unzip_first_entry(raw, raw_len, &unzipped, &len) != 0) return -1;
        buf = unzipped;
    }

    // Standard Steam manifest binary wrapper starts with magic 0x71F617D0 + u32 payload_len
    const uint8_t *payload = buf;
    size_t payload_len = len;
    if (len >= 8 && rd32le(buf) == 0x71F617D0u) {
        uint32_t plen = rd32le(buf + 4);
        if (8u + (size_t)plen > len) { free(unzipped); return -1; }
        payload = buf + 8;
        payload_len = plen;
    }

    size_t cap = 0;
    P2PbReader r;
    p2_pb_reader_init(&r, payload, payload_len);
    P2PbField f;
    int st;
    while ((st = p2_pb_next(&r, &f)) > 0) {
        if (f.field == 1 && f.wire == 2) {
            P2ManifestFile mf;
            if (parse_file_mapping(f.bytes, f.len, depot_key, &mf) != 0) continue;
            // Skip directory-only entries (EDepotFileFlag_Directory = 0x40)
            if ((mf.flags & 0x40u) != 0) {
                free(mf.path);
                free(mf.chunks);
                continue;
            }
            if (out->file_count == cap) {
                size_t nc = cap ? cap * 2 : 128;
                P2ManifestFile *arr = realloc(out->files, nc * sizeof(*arr));
                if (!arr) {
                    free(mf.path); free(mf.chunks);
                    p2_steam_manifest_free(out);
                    free(unzipped);
                    return -1;
                }
                out->files = arr;
                cap = nc;
            }
            out->files[out->file_count++] = mf;
            out->total_size += mf.size;
            out->total_chunks += mf.chunk_count;
        }
    }
    free(unzipped);
    if (st < 0) { p2_steam_manifest_free(out); return -1; }
    return 0;
}

void p2_steam_manifest_free(P2SteamManifest *m) {
    if (!m) return;
    for (size_t i = 0; i < m->file_count; ++i) {
        free(m->files[i].path);
        free(m->files[i].chunks);
    }
    free(m->files);
    memset(m, 0, sizeof(*m));
}
