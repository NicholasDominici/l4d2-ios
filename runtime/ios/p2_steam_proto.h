// Steam3 wire protocol primitives, protobuf encoder/decoder, text VDF depot parser,
// AES-256 symmetric decryptor, VZip/ZIP chunk decompressor, and manifest parser.
// Pure C (portable to both macOS host unit tests and iOS runtime).
#pragma once
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Steam EMsg constants (bit 31 = 0x80000000 marks protobuf-framed messages)
#define P2_STEAM_PROTO_MASK                 0x80000000u
#define P2_EMSG_MULTI                       1u
#define P2_EMSG_SERVICE_METHOD_CALL_CLIENT  151u
#define P2_EMSG_SERVICE_METHOD_RESPONSE     147u
#define P2_EMSG_CLIENT_HEARTBEAT            703u
#define P2_EMSG_CLIENT_LOGON_RESPONSE       751u
#define P2_EMSG_CLIENT_LICENSE_LIST         780u
#define P2_EMSG_CLIENT_GET_DEPOT_KEY        5438u
#define P2_EMSG_CLIENT_GET_DEPOT_KEY_RESP   5439u
#define P2_EMSG_CLIENT_LOGON                5514u
#define P2_EMSG_PICS_PRODUCT_INFO_REQ       8903u
#define P2_EMSG_PICS_PRODUCT_INFO_RESP      8904u

// Growable byte buffer for protobuf / packet construction
typedef struct {
    uint8_t *data;
    size_t len;
    size_t cap;
    int oom;
} P2PbBuf;

void p2_pb_init(P2PbBuf *b);
void p2_pb_free(P2PbBuf *b);
void p2_pb_write_raw(P2PbBuf *b, const void *src, size_t n);
void p2_pb_write_u32le(P2PbBuf *b, uint32_t v);
void p2_pb_write_u64le(P2PbBuf *b, uint64_t v);
void p2_pb_write_varint(P2PbBuf *b, uint64_t v);
void p2_pb_field_varint(P2PbBuf *b, uint32_t field, uint64_t v);
void p2_pb_field_fixed64(P2PbBuf *b, uint32_t field, uint64_t v);
void p2_pb_field_bytes(P2PbBuf *b, uint32_t field, const void *data, size_t len);
void p2_pb_field_string(P2PbBuf *b, uint32_t field, const char *s);

// Streaming protobuf reader
typedef struct {
    const uint8_t *p;
    const uint8_t *end;
} P2PbReader;

typedef struct {
    uint32_t field;
    uint32_t wire;
    uint64_t varint;
    const uint8_t *bytes;
    size_t len;
} P2PbField;

void p2_pb_reader_init(P2PbReader *r, const uint8_t *data, size_t len);
int p2_pb_next(P2PbReader *r, P2PbField *out);

// Steam CM protobuf packet framing: [u32 emsg|PROTO_MASK][u32 hdr_len][hdr][body]
typedef struct {
    uint32_t emsg;
    int is_proto;
    uint64_t steamid;
    int32_t sessionid;
    uint64_t jobid_source;
    uint64_t jobid_target;
    int32_t eresult;
    char target_job_name[128];
    const uint8_t *body;
    size_t body_len;
} P2SteamPacket;

int p2_steam_pack_msg(P2PbBuf *out, uint32_t emsg, uint64_t steamid, int32_t sessionid,
                      uint64_t jobid_source, const char *target_job_name,
                      const uint8_t *body, size_t body_len);
int p2_steam_unpack_msg(const uint8_t *raw, size_t raw_len, P2SteamPacket *out);

// Unpacks CMsgMulti (gunzipping if size_unzipped > 0) and calls cb for each inner packet.
typedef void (*p2_steam_packet_cb)(void *ctx, const uint8_t *pkt, size_t pkt_len);
int p2_steam_unpack_multi(const uint8_t *body, size_t body_len, p2_steam_packet_cb cb, void *ctx);

// Builds ASN.1 DER RSAPublicKey (PKCS#1) from hex modulus & hex exponent strings.
// Returns 0 on success with DER written to out_der.
int p2_steam_build_rsa_der(const char *mod_hex, const char *exp_hex, P2PbBuf *out_der);

// Encodes IAuthenticationService protobuf request payloads:
int p2_steam_encode_begin_auth_credentials(const char *account_name,
                                           const char *encrypted_password_b64,
                                           uint64_t encryption_timestamp,
                                           P2PbBuf *out);
int p2_steam_encode_begin_auth_qr(P2PbBuf *out);
int p2_steam_encode_update_guard_code(uint64_t client_id, uint64_t steamid,
                                      const char *code, int32_t code_type,
                                      P2PbBuf *out);
int p2_steam_encode_poll_auth_status(uint64_t client_id, const uint8_t *request_id,
                                     size_t request_id_len, P2PbBuf *out);

// Base64 helpers (standard RFC 4648)
int p2_b64_encode(const uint8_t *in, size_t in_len, char *out, size_t out_cap);
int p2_b64_decode(const char *in, size_t in_len, uint8_t *out, size_t out_cap, size_t *out_len);

// Steam symmetric AES-256 decrypt: 16-byte AES-256-ECB encrypted IV + AES-256-CBC (PKCS7)
int p2_steam_symmetric_decrypt(const uint8_t *in, size_t in_len,
                               const uint8_t key[32],
                               uint8_t **out_buf, size_t *out_len);

// Decompress a Steam CDN chunk (supports ZIP 'PK\x03\x04' and VZip/LZMA 'VZ')
int p2_steam_decompress_chunk(const uint8_t *in, size_t in_len,
                              uint32_t expected_uncompressed,
                              uint8_t **out_buf, size_t *out_len);

// Extract first entry from a standard ZIP archive (used for manifests & user-imported ZIPs)
int p2_steam_unzip_first_entry(const uint8_t *zip, size_t zip_len,
                               uint8_t **out_buf, size_t *out_len);

// Portal 2 / Steam AppInfo text VDF depot descriptor
typedef struct {
    uint32_t depot_id;
    uint64_t manifest_gid;
    uint64_t maxsize;
    char oslist[32];
    char language[32];
    int is_linux;
    int low_violence;
} P2SteamDepotInfo;

// Parses Steam PICS AppInfo text VDF buffer and returns depots needed for iOS:
// shared/english game depots (is_linux = 0) + Linux binary depot (is_linux = 1).
int p2_steam_parse_app_depots(const char *vdf_text, size_t vdf_len,
                              P2SteamDepotInfo *out_depots, size_t max_depots,
                              size_t *out_count);

// Parsed Steam depot manifest structures
typedef struct {
    uint8_t sha[20];
    uint32_t crc;
    uint64_t offset;
    uint32_t cb_original;
    uint32_t cb_compressed;
} P2ManifestChunk;

typedef struct {
    char *path; // normalized POSIX relative path (forward slashes, sanitized)
    uint64_t size;
    uint32_t flags;
    uint8_t sha_content[20];
    P2ManifestChunk *chunks;
    size_t chunk_count;
} P2ManifestFile;

typedef struct {
    P2ManifestFile *files;
    size_t file_count;
    uint64_t total_size;
    size_t total_chunks;
} P2SteamManifest;

// Parses a downloaded depot manifest (ZIP-wrapped or raw 0x71F617D0 protobuf) and decrypts
// filenames using `depot_key` (if non-NULL).
int p2_steam_parse_manifest(const uint8_t *raw, size_t raw_len,
                            const uint8_t depot_key[32],
                            P2SteamManifest *out);
void p2_steam_manifest_free(P2SteamManifest *m);

#ifdef __cplusplus
}
#endif
