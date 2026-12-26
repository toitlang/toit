// Copyright (C) 2026 Toit contributors.
//
// This library is free software; you can redistribute it and/or
// modify it under the terms of the GNU Lesser General Public
// License as published by the Free Software Foundation; version
// 2.1 only.
//
// This library is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
// Lesser General Public License for more details.
//
// The license can be found in the file `LICENSE` in the top level
// directory of this repository.

// Mbed TLS 4.x SSL/X.509 configuration for EC618 (Cortex-M3, FreeRTOS).
// Paired with ec618_psa_config.h via TF_PSA_CRYPTO_CONFIG_FILE.

#ifndef MBEDTLS_EC618_CONFIG_H
#define MBEDTLS_EC618_CONFIG_H

#define MBEDTLS_CONFIG_VERSION 0x04000000

// Smaller SSL buffers for constrained RAM
#define MBEDTLS_SSL_IN_CONTENT_LEN  7800
#define MBEDTLS_SSL_OUT_CONTENT_LEN 3800

// --- SSL/TLS ---
#define MBEDTLS_ERROR_C
#define MBEDTLS_SSL_CLI_C
#define MBEDTLS_SSL_TLS_C
#define MBEDTLS_SSL_PROTO_TLS1_2
#define MBEDTLS_SSL_MAX_FRAGMENT_LENGTH
#define MBEDTLS_SSL_SESSION_TICKETS
#define MBEDTLS_SSL_SERVER_NAME_INDICATION
#define MBEDTLS_SSL_EXTENDED_MASTER_SECRET
#define MBEDTLS_SSL_ENCRYPT_THEN_MAC
#define MBEDTLS_SSL_ALPN

// --- X.509 ---
#define MBEDTLS_X509_USE_C
#define MBEDTLS_X509_CRT_PARSE_C
#define MBEDTLS_X509_RSASSA_PSS_SUPPORT
#define MBEDTLS_X509_TRUSTED_CERTIFICATE_CALLBACK

// --- Key exchange ---
#define MBEDTLS_KEY_EXCHANGE_ECDHE_RSA_ENABLED
#define MBEDTLS_KEY_EXCHANGE_ECDHE_ECDSA_ENABLED

// Allow direct struct access for Toit VM consumers
#define MBEDTLS_ALLOW_PRIVATE_ACCESS

#endif  // MBEDTLS_EC618_CONFIG_H
