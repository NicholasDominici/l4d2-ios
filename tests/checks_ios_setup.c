// Unit checks for iOS Steam3 wire protocol, VDF depot parser, AES-256 manifest
// decryption, RSA DER encoding, and on-device ELF prep readiness.
#include "checks.h"
#include <CommonCrypto/CommonCryptor.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "../runtime/ios/p2_elfprep.c"
#include "../runtime/ios/p2_steam_proto.c"

RT_CHECK(ios_steam_packet_roundtrip) {
    const uint8_t payload[] = {0x08, 0x01, 0x12, 0x03, 'a', 'b', 'c'};
    P2PbBuf buf;
    p2_pb_init(&buf);
    assert(p2_steam_pack_msg(&buf, P2_EMSG_SERVICE_METHOD_CALL_CLIENT,
                             0x0110000100001234ULL, 42, 9001,
                             "ContentServerDirectory.GetManifestRequestCode#1",
                             payload, sizeof(payload)) == 0);
    P2SteamPacket pkt;
    assert(p2_steam_unpack_msg(buf.data, buf.len, &pkt) == 0);
    assert(pkt.is_proto == 1);
    assert(pkt.emsg == P2_EMSG_SERVICE_METHOD_CALL_CLIENT);
    assert(pkt.steamid == 0x0110000100001234ULL);
    assert(pkt.sessionid == 42);
    assert(pkt.jobid_source == 9001);
    assert(!strcmp(pkt.target_job_name, "ContentServerDirectory.GetManifestRequestCode#1"));
    assert(pkt.body_len == sizeof(payload));
    assert(memcmp(pkt.body, payload, sizeof(payload)) == 0);
    p2_pb_free(&buf);
}

RT_CHECK(ios_steam_rsa_der_encoding) {
    P2PbBuf der;
    p2_pb_init(&der);
    // High bit set (0xB2...) must prepend 0x00 in ASN.1 INTEGER
    assert(p2_steam_build_rsa_der("B2C6C4E5", "010001", &der) == 0);
    assert(der.len > 10);
    assert(der.data[0] == 0x30); // SEQUENCE
    assert(der.data[2] == 0x02); // INTEGER modulus
    assert(der.data[3] == 5);    // 4 bytes + 1 leading zero
    assert(der.data[4] == 0x00);
    assert(der.data[5] == 0xB2);
    p2_pb_free(&der);
}

RT_CHECK(ios_steam_vdf_depot_selection) {
    const char *vdf =
        "\"620\"\n"
        "{\n"
        "  \"depots\"\n"
        "  {\n"
        "    \"621\"\n"
        "    {\n"
        "      \"manifests\"\n"
        "      {\n"
        "        \"public\" { \"gid\" \"111111111111111111\" \"size\" \"9000000000\" }\n"
        "      }\n"
        "    }\n"
        "    \"622\"\n"
        "    {\n"
        "      \"config\" { \"oslist\" \"windows\" }\n"
        "      \"manifests\" { \"public\" { \"gid\" \"222222\" } }\n"
        "    }\n"
        "    \"625\"\n"
        "    {\n"
        "      \"config\" { \"language\" \"french\" }\n"
        "      \"manifests\" { \"public\" { \"gid\" \"555555\" } }\n"
        "    }\n"
        "    \"661\"\n"
        "    {\n"
        "      \"config\" { \"oslist\" \"linux\" }\n"
        "      \"manifests\" { \"public\" { \"gid\" \"661661661\" \"size\" \"90000000\" } }\n"
        "    }\n"
        "  }\n"
        "}\n";
    P2SteamDepotInfo depots[8];
    size_t n = 0;
    assert(p2_steam_parse_app_depots(vdf, strlen(vdf), depots, 8, &n) == 0);
    assert(n == 2);
    assert(depots[0].depot_id == 621 && depots[0].is_linux == 0 && depots[0].manifest_gid == 111111111111111111ULL);
    assert(depots[1].depot_id == 661 && depots[1].is_linux == 1 && depots[1].manifest_gid == 661661661ULL);
}

static void steam_sym_encrypt_for_test(const uint8_t *plain, size_t len, const uint8_t key[32],
                                       uint8_t *out, size_t *out_len) {
    uint8_t iv[16];
    for (int i = 0; i < 16; ++i) iv[i] = (uint8_t)(0x10 + i);
    size_t n1 = 0, n2 = 0;
    assert(CCCrypt(kCCEncrypt, kCCAlgorithmAES, kCCOptionECBMode, key, 32, NULL, iv, 16, out, 16, &n1) == kCCSuccess);
    assert(CCCrypt(kCCEncrypt, kCCAlgorithmAES, kCCOptionPKCS7Padding, key, 32, iv, plain, len, out + 16, 256, &n2) == kCCSuccess);
    *out_len = n1 + n2;
}

RT_CHECK(ios_steam_manifest_decrypt_and_parse) {
    uint8_t key[32];
    for (int i = 0; i < 32; ++i) key[i] = (uint8_t)(0xA0 + i);

    // Encrypt "portal2\\pak01_dir.vpk" the way Steam encrypts manifest filenames
    const char *fname = "portal2\\pak01_dir.vpk";
    uint8_t enc[256];
    size_t enc_len = 0;
    steam_sym_encrypt_for_test((const uint8_t *)fname, strlen(fname), key, enc, &enc_len);
    char b64[512];
    assert(p2_b64_encode(enc, enc_len, b64, sizeof(b64)) > 0);

    // Build ContentManifestPayload wrapped with 0x71F617D0 header
    uint8_t sha[20] = {1, 2, 3, 4, 5, 6, 7, 8, 9, 10};
    P2PbBuf chunk, fm, payload, wrapped;
    p2_pb_init(&chunk);
    p2_pb_field_bytes(&chunk, 1, sha, 20);
    p2_pb_field_varint(&chunk, 3, 0);
    p2_pb_field_varint(&chunk, 4, 1234);
    p2_pb_field_varint(&chunk, 5, 567);

    p2_pb_init(&fm);
    p2_pb_field_string(&fm, 1, b64);
    p2_pb_field_varint(&fm, 2, 1234);
    p2_pb_field_varint(&fm, 3, 0);
    p2_pb_field_bytes(&fm, 6, chunk.data, chunk.len);

    p2_pb_init(&payload);
    p2_pb_field_bytes(&payload, 1, fm.data, fm.len);

    p2_pb_init(&wrapped);
    p2_pb_write_u32le(&wrapped, 0x71F617D0u);
    p2_pb_write_u32le(&wrapped, (uint32_t)payload.len);
    p2_pb_write_raw(&wrapped, payload.data, payload.len);

    P2SteamManifest m;
    assert(p2_steam_parse_manifest(wrapped.data, wrapped.len, key, &m) == 0);
    assert(m.file_count == 1);
    assert(!strcmp(m.files[0].path, "portal2/pak01_dir.vpk"));
    assert(m.files[0].size == 1234);
    assert(m.files[0].chunk_count == 1);
    assert(m.files[0].chunks[0].cb_original == 1234);
    p2_steam_manifest_free(&m);

    p2_pb_free(&chunk);
    p2_pb_free(&fm);
    p2_pb_free(&payload);
    p2_pb_free(&wrapped);
}

RT_CHECK(ios_steam_qr_auth_encode) {
    P2PbBuf buf;
    p2_pb_init(&buf);
    assert(p2_steam_encode_begin_auth_qr(&buf) == 0);
    assert(buf.len > 4);
    P2PbReader r;
    P2PbField f;
    p2_pb_reader_init(&r, buf.data, buf.len);
    int saw_device_name = 0, saw_platform = 0, saw_details = 0;
    while (p2_pb_next(&r, &f)) {
        if (f.field == 1 && f.wire == 2 && f.len > 0) saw_device_name = 1;
        else if (f.field == 2 && f.wire == 0 && f.varint == 1) saw_platform = 1;
        else if (f.field == 3 && f.wire == 2 && f.len > 0) saw_details = 1;
    }
    assert(saw_device_name && saw_platform && saw_details);
    p2_pb_free(&buf);
}

RT_CHECK(ios_steam_vzip_lzma1_decompress) {
    static const uint8_t vzip[] = {
        0x56, 0x5a, 0x61, 0x00, 0x00, 0x00, 0x00, 0x5d, 0x00, 0x00, 0x80, 0x00, 0x00, 0x20, 0x9c, 0x08,
        0xa7, 0x56, 0x2f, 0x43, 0x19, 0x4f, 0x1a, 0xd4, 0x8b, 0xc8, 0x2c, 0xb9, 0x61, 0x82, 0x96, 0xfb,
        0x60, 0x30, 0xe8, 0x7f, 0x47, 0x76, 0x95, 0x8d, 0x5b, 0xeb, 0x30, 0x5b, 0x67, 0xaf, 0x12, 0x38,
        0x2f, 0x18, 0x02, 0x0c, 0xc7, 0x67, 0xd2, 0x9a, 0xf9, 0xde, 0x78, 0x66, 0x2b, 0x81, 0x5e, 0x49,
        0x66, 0x2d, 0x57, 0xf8, 0x6b, 0x94, 0x16, 0x1b, 0xcb, 0x61, 0xfd, 0x1d, 0x60, 0xff, 0x34, 0x11,
        0x7b, 0xa9, 0xba, 0x6b, 0xf4, 0x45, 0x51, 0x00, 0xbd, 0x8d, 0x96, 0x8c, 0xa7, 0xdf, 0xb3, 0xe8,
        0x4a, 0xc6, 0x0f, 0x19, 0xf7, 0x5e, 0x9b, 0x6f, 0x62, 0x50, 0x93, 0x1a, 0x55, 0x61, 0x88, 0x5e,
        0x47, 0xd4, 0x80, 0x07, 0xeb, 0x0a, 0xd1, 0xcb, 0xbb, 0xe9, 0x9c, 0x98, 0x7f, 0xf9, 0x9d, 0xb5,
        0x05, 0x53, 0x02, 0x42, 0x48, 0x94, 0x40, 0x54, 0x4c, 0x92, 0xaf, 0xff, 0xe9, 0x31, 0x50, 0x00,
        0x03, 0xee, 0xfc, 0x78, 0x04, 0x03, 0x00, 0x00, 0x7a, 0x76
    };
    const char *phrase = "Aperture Science Handheld Portal Device - Test Chamber 01! ";
    size_t plen = strlen(phrase);
    uint8_t *out = NULL;
    size_t out_len = 0;
    assert(p2_steam_decompress_chunk(vzip, sizeof(vzip), 772, &out, &out_len) == 0);
    assert(out_len == 772);
    for (int i = 0; i < 12; ++i) {
        assert(memcmp(out + (size_t)i * plen, phrase, plen) == 0);
    }
    for (int i = 0; i < 64; ++i) {
        assert(out[12 * plen + (size_t)i] == (uint8_t)i);
    }
    free(out);
}

RT_CHECK(ios_elfprep_readiness_check) {
    assert(p2_elfprep_is_ready("portal2", "/nonexistent/prep/dir") == 0);
}
