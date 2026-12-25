/* SPDX-License-Identifier: MIT OR GPL-3.0-or-later */
#ifndef MACHBOX_WG_LOCAL_H
#define MACHBOX_WG_LOCAL_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Generates an X25519 WireGuard keypair as base64 C strings. Returns 0 on success, -1 on error.
int32_t machbox_wg_generate_keypair(char *out_priv_b64, size_t priv_cap,
                                    char *out_pub_b64, size_t pub_cap);

/// Renders an offline WireGuard client config routing ONLY 10.7.0.1/32 via 127.0.0.1:<port>.
/// Returns 0 on success, -1 on error.
int32_t machbox_wg_render_local_conf(const char *client_priv_b64,
                                     const char *server_pub_b64,
                                     uint16_t port,
                                     char *out_conf,
                                     size_t out_cap);

/// Starts an on-demand single-peer WireGuard reflector on 127.0.0.1:<port> (`client_ip` <-> `loopback_ip`).
/// Never prints private keys. Caller must free handle with `machbox_wg_local_stop`.
void *machbox_wg_local_start(const char *server_priv_b64,
                             const char *client_pub_b64,
                             const char *client_ip,
                             const char *loopback_ip,
                             uint16_t port,
                             char *err_buf,
                             size_t err_cap);

/// Returns the bound local UDP port for an active reflector handle (useful when started with port 0).
uint16_t machbox_wg_local_bound_port(const void *handle);

/// Reads atomic packet counters for an active local reflector handle (any pointer may be NULL).
/// Returns 0 on success, -1 if handle is NULL.
int32_t machbox_wg_local_stats(const void *handle,
                               uint64_t *out_rx_packets,
                               uint64_t *out_handshake_ok,
                               uint64_t *out_decrypt_errors,
                               uint64_t *out_reflected_packets);

/// Signals the reflector loop to exit, joins the worker thread, closes the UDP socket, and frees memory.
void machbox_wg_local_stop(void *handle);

#ifdef __cplusplus
}
#endif

#endif
