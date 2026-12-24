// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by the LGPL-2.1 license in LICENSE.
#pragma once

// User additions to TF-PSA-Crypto's default crypto_config.h for host builds.
#define MBEDTLS_PLATFORM_MEMORY 1
#define MBEDTLS_THREADING_C 1
#define MBEDTLS_THREADING_PTHREAD 1
#define MBEDTLS_PSA_ASSUME_EXCLUSIVE_BUFFERS 1

// Trim unused legacy/storage/self-test modules enabled by upstream defaults.
// MD5 must stay: the key derivation of encrypted PEM keys in the traditional
// format ("DEK-Info") needs it.
#undef PSA_WANT_ALG_RIPEMD160
#undef MBEDTLS_PSA_CRYPTO_STORAGE_C
#undef MBEDTLS_PSA_ITS_FILE_C
#undef MBEDTLS_SELF_TEST
