#include <stdint.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <errno.h>

#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "freertos/semphr.h"

#include "nvs.h"
#include "nvs_flash.h"
#include "esp_log.h"
#include "esp_event.h"
#include "esp_netif.h"
#include "esp_wifi.h"
#include "mdns.h"
#include "usb_device_uac.h"
#include "tusb.h"

#include "lwip/sockets.h"
#include "lwip/netdb.h"

#include "wifi_secrets.h"

static const char *TAG = "remote-voice-usb";

#define MDNS_NAME             "remote-voice-usb"
#define TCP_PORT              27189
#define UDP_PORT              27190
#define FRAME_MAGIC_0         0xAA
#define FRAME_MAGIC_1         0x55
#define FRAME_TYPE_DOWNLINK   0x01
#define FRAME_TYPE_UPLINK     0x02
#define FRAME_TYPE_STATUS     0x03
#define FRAME_TYPE_COMMAND    0x04
#define FRAME_TYPE_UDP_HELLO  0x05
#define FRAME_TYPE_DIAG_REQ   0x06
#define FRAME_TYPE_TONE_TEST  0x07

#define CMD_QUERY_STATUS      0x03

#define MAX_PAYLOAD_LEN       2048
#define DOWNLINK_BUF_SIZE     32768
#define UPLINK_BUF_SIZE       32768
#define UPLINK_PREBUF_BYTES   5760   // 60ms @ 48kHz mono Int16
#define MAX_UPLINK_QUEUE      23040  // 240ms @ 48kHz mono Int16
#define TRIM_UPLINK_TARGET    7680   // 80ms @ 48kHz mono Int16
#define DOWNLINK_BATCH_BYTES  1920   // 20ms @ 48kHz mono Int16 (960 samples)

// Standard IMA/DVI-ADPCM tables (shared identically with iOS VoiceBridgeClient.swift)
static const int8_t k_adpcm_index_table[16] = {
    -1, -1, -1, -1, 2, 4, 6, 8,
    -1, -1, -1, -1, 2, 4, 6, 8
};

static const int16_t k_adpcm_step_table[89] = {
        7,     8,     9,    10,    11,    12,    13,    14,    16,    17,
       19,    21,    23,    25,    28,    31,    34,    37,    41,    45,
       50,    55,    60,    66,    73,    80,    88,    97,   107,   118,
      130,   143,   157,   173,   190,   209,   230,   253,   279,   307,
      337,   371,   408,   449,   494,   544,   598,   658,   724,   796,
      876,   963,  1060,  1166,  1282,  1411,  1552,  1707,  1878,  2066,
     2272,  2499,  2749,  3024,  3327,  3660,  4026,  4428,  4871,  5358,
     5894,  6484,  7132,  7845,  8630,  9493, 10442, 11487, 12635, 13899,
    15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767
};

typedef struct {
    int32_t predictor;
    int32_t step_index;
} adpcm_state_t;

static adpcm_state_t s_enc_state = {0, 0};

static size_t adpcm_encode_block(const int16_t *samples, size_t sample_count, uint8_t *out, adpcm_state_t *state) {
    if (sample_count == 0) return 0;
    int32_t pred = samples[0];
    int32_t idx = state->step_index;
    if (idx < 0) idx = 0;
    if (idx > 88) idx = 88;

    size_t nibbles = sample_count - 1;
    out[0] = (uint8_t)(pred & 0xFF);
    out[1] = (uint8_t)((pred >> 8) & 0xFF);
    out[2] = (uint8_t)idx;
    out[3] = (uint8_t)(nibbles & 1);

    size_t out_pos = 4;
    uint8_t pending = 0;
    for (size_t i = 1; i < sample_count; i++) {
        int32_t diff = (int32_t)samples[i] - pred;
        uint8_t code = 0;
        if (diff < 0) {
            code = 8;
            diff = -diff;
        }
        int32_t step = k_adpcm_step_table[idx];
        int32_t vpdiff = step >> 3;
        if (diff >= step) {
            code |= 4;
            diff -= step;
            vpdiff += step;
        }
        step >>= 1;
        if (diff >= step) {
            code |= 2;
            diff -= step;
            vpdiff += step;
        }
        step >>= 1;
        if (diff >= step) {
            code |= 1;
            vpdiff += step;
        }
        if (code & 8) pred -= vpdiff;
        else pred += vpdiff;
        if (pred > 32767) pred = 32767;
        if (pred < -32768) pred = -32768;

        idx += k_adpcm_index_table[code];
        if (idx < 0) idx = 0;
        if (idx > 88) idx = 88;

        if (((i - 1) & 1) == 0) {
            pending = code & 0x0F;
        } else {
            out[out_pos++] = (uint8_t)(pending | ((code & 0x0F) << 4));
        }
    }
    if (nibbles & 1) {
        out[out_pos++] = pending;
    }

    state->predictor = pred;
    state->step_index = idx;
    return out_pos;
}

static size_t adpcm_decode_block(const uint8_t *in, size_t in_len, int16_t *out, size_t max_samples) {
    if (in_len < 4 || max_samples == 0) return 0;
    int32_t pred = (int16_t)((uint16_t)in[0] | ((uint16_t)in[1] << 8));
    int32_t idx = in[2];
    if (idx > 88) idx = 88;
    uint8_t odd_flag = in[3] & 1;

    size_t data_bytes = in_len - 4;
    size_t nibbles = (data_bytes * 2 > odd_flag) ? (data_bytes * 2 - odd_flag) : 0;
    size_t count = 1 + nibbles;
    if (count > max_samples) count = max_samples;

    out[0] = (int16_t)pred;
    for (size_t k = 0; k + 1 < count; k++) {
        uint8_t byte = in[4 + (k >> 1)];
        uint8_t code = (k & 1) ? ((byte >> 4) & 0x0F) : (byte & 0x0F);

        int32_t step = k_adpcm_step_table[idx];
        int32_t vpdiff = step >> 3;
        if (code & 4) vpdiff += step;
        if (code & 2) vpdiff += (step >> 1);
        if (code & 1) vpdiff += (step >> 2);

        if (code & 8) pred -= vpdiff;
        else pred += vpdiff;
        if (pred > 32767) pred = 32767;
        if (pred < -32768) pred = -32768;

        idx += k_adpcm_index_table[code];
        if (idx < 0) idx = 0;
        if (idx > 88) idx = 88;

        out[k + 1] = (int16_t)pred;
    }
    return count;
}

static uint8_t s_dl_buf[DOWNLINK_BUF_SIZE];
static size_t s_dl_rd = 0;
static size_t s_dl_wr = 0;
static size_t s_dl_cnt = 0;
static portMUX_TYPE s_dl_mux = portMUX_INITIALIZER_UNLOCKED;
static TaskHandle_t s_udp_tx_task_handle = NULL;

static uint8_t s_uplink_buf[UPLINK_BUF_SIZE];
static size_t s_uplink_rd = 0;
static size_t s_uplink_wr = 0;
static size_t s_uplink_cnt = 0;
static bool s_uplink_primed = false;
static portMUX_TYPE s_uplink_mux = portMUX_INITIALIZER_UNLOCKED;

static volatile uint32_t s_stat_dl_in = 0;
static volatile uint32_t s_stat_udp_tx = 0;
static volatile uint32_t s_stat_ul_rx = 0;
static volatile uint32_t s_stat_mic_out_ok = 0;
static volatile uint32_t s_stat_mic_out_empty = 0;
static volatile int32_t  s_stat_ul_peak = 0;
static volatile int32_t  s_stat_ul_peak_max = 0;
static volatile int      s_tone_frames_left = 0;
static uint32_t          s_tone_phase = 0;

// 500 Hz sine wave @ 48kHz = 96 samples/period
static const int16_t k_sine96[96] = {
         0,   1046,   2088,   3121,   4141,   5143,   6123,   7077,
      8000,   8889,   9740,  10550,  11314,  12029,  12693,  13303,
     13856,  14350,  14782,  15151,  15455,  15693,  15863,  15966,
     16000,  15966,  15863,  15693,  15455,  15151,  14782,  14350,
     13856,  13303,  12693,  12029,  11314,  10550,   9740,   8889,
      8000,   7077,   6123,   5143,   4141,   3121,   2088,   1046,
         0,  -1046,  -2088,  -3121,  -4141,  -5143,  -6123,  -7077,
     -8000,  -8889,  -9740, -10550, -11314, -12029, -12693, -13303,
    -13856, -14350, -14782, -15151, -15455, -15693, -15863, -15966,
    -16000, -15966, -15863, -15693, -15455, -15151, -14782, -14350,
    -13856, -13303, -12693, -12029, -11314, -10550,  -9740,  -8889,
     -8000,  -7077,  -6123,  -5143,  -4141,  -3121,  -2088,  -1046
};

static SemaphoreHandle_t s_sock_mutex = NULL;
static volatile int s_client_sock = -1;
static bool s_mdns_started = false;

static SemaphoreHandle_t s_udp_mutex = NULL;
static volatile int s_udp_sock = -1;
static struct sockaddr_in s_udp_peer = {0};
static volatile bool s_has_udp_peer = false;
static uint16_t s_udp_tx_seq = 0;

static volatile bool s_usb_mounted = false;
static volatile bool s_spk_active = false;
static volatile bool s_mic_active = false;
static volatile TickType_t s_last_spk_tick = 0;
static volatile TickType_t s_last_mic_tick = 0;
static volatile bool s_status_dirty = true;
static volatile uint32_t s_uac_mute = 0;
static volatile uint32_t s_uac_volume = 100;

static void flush_uplink_buf(void) {
    taskENTER_CRITICAL(&s_uplink_mux);
    s_uplink_rd = 0;
    s_uplink_wr = 0;
    s_uplink_cnt = 0;
    s_uplink_primed = false;
    taskEXIT_CRITICAL(&s_uplink_mux);
}

static void flush_downlink_buf(void) {
    taskENTER_CRITICAL(&s_dl_mux);
    s_dl_rd = 0;
    s_dl_wr = 0;
    s_dl_cnt = 0;
    taskEXIT_CRITICAL(&s_dl_mux);
}

static int send_all(int sock, const uint8_t *data, size_t len) {
    size_t sent = 0;
    while (sent < len) {
        int r = send(sock, data + sent, len - sent, 0);
        if (r <= 0) {
            return -1;
        }
        sent += (size_t)r;
    }
    return 0;
}

static void tcp_send_frame(uint8_t type, uint8_t flags, const uint8_t *payload, uint16_t len) {
    if (len > MAX_PAYLOAD_LEN) return;

    static uint8_t pkt[7 + MAX_PAYLOAD_LEN];
    pkt[0] = FRAME_MAGIC_0;
    pkt[1] = FRAME_MAGIC_1;
    pkt[2] = type;
    pkt[3] = flags;
    pkt[4] = (uint8_t)(len & 0xFF);
    pkt[5] = (uint8_t)((len >> 8) & 0xFF);

    uint8_t csum = type ^ flags ^ pkt[4] ^ pkt[5];
    for (uint16_t i = 0; i < len; i++) {
        pkt[6 + i] = payload[i];
        csum ^= payload[i];
    }
    pkt[6 + len] = csum;

    if (xSemaphoreTake(s_sock_mutex, pdMS_TO_TICKS(50)) == pdTRUE) {
        int sock = s_client_sock;
        if (sock >= 0) {
            if (send_all(sock, pkt, (size_t)(7 + len)) < 0) {
                close(sock);
                s_client_sock = -1;
            }
        }
        xSemaphoreGive(s_sock_mutex);
    }
}

static void send_status_frame(void) {
    char json[128];
    int usb = s_usb_mounted ? 1 : 0;
    int spk = s_spk_active ? 1 : 0;
    int mic = s_mic_active ? 1 : 0;
    unsigned audio = mic ? 3U : 0U;
    int n = snprintf(
        json, sizeof(json),
        "{\"mode\":\"usb\",\"usb\":%d,\"spk\":%d,\"mic\":%d,\"audio\":%u}",
        usb, spk, mic, audio
    );
    if (n > 0) {
        if (n >= (int)sizeof(json)) n = (int)sizeof(json) - 1;
        tcp_send_frame(FRAME_TYPE_STATUS, 0, (const uint8_t *)json, (uint16_t)n);
    }
}

static void push_uplink_pcm(const uint8_t *pcm, size_t len) {
    if (!pcm || len == 0) return;
    if (len > UPLINK_BUF_SIZE) {
        pcm += (len - UPLINK_BUF_SIZE);
        len = UPLINK_BUF_SIZE;
    }
    taskENTER_CRITICAL(&s_uplink_mux);
    if (s_uplink_cnt + len > MAX_UPLINK_QUEUE) {
        size_t target_keep = (len < TRIM_UPLINK_TARGET) ? (TRIM_UPLINK_TARGET - len) : 0;
        if (s_uplink_cnt > target_keep) {
            size_t drop = s_uplink_cnt - target_keep;
            s_uplink_rd = (s_uplink_rd + drop) % UPLINK_BUF_SIZE;
            s_uplink_cnt -= drop;
        }
    }
    size_t first = UPLINK_BUF_SIZE - s_uplink_wr;
    if (first > len) first = len;
    memcpy(s_uplink_buf + s_uplink_wr, pcm, first);
    if (len > first) {
        memcpy(s_uplink_buf, pcm + first, len - first);
    }
    s_uplink_wr = (s_uplink_wr + len) % UPLINK_BUF_SIZE;
    s_uplink_cnt += len;
    taskEXIT_CRITICAL(&s_uplink_mux);
}

static void handle_uplink_samples(const int16_t *samples, size_t count) {
    if (!samples || count == 0) return;

    s_stat_ul_rx++;
    int32_t peak = 0;
    for (size_t i = 0; i < count; i++) {
        int32_t a = abs((int)samples[i]);
        if (a > peak) peak = a;
    }
    if (peak > s_stat_ul_peak) s_stat_ul_peak = peak;
    if (peak > s_stat_ul_peak_max) s_stat_ul_peak_max = peak;

    // Native 48kHz Int16 mono
    push_uplink_pcm((const uint8_t *)samples, count * 2);
}

// MARK: - USB Audio (UAC) Callbacks

static esp_err_t uac_output_cb(uint8_t *buf, size_t len, void *arg) {
    (void)arg;
    s_last_spk_tick = xTaskGetTickCount();
    s_stat_dl_in++;

    if (!buf || len < 4 || !s_has_udp_peer) {
        return ESP_OK;
    }

    // Downmix 48kHz stereo Int16 LE -> 48kHz mono Int16 LE
    const int16_t *stereo = (const int16_t *)buf;
    size_t frames = len / 4;
    static int16_t mono_buf[1024];
    size_t offset = 0;
    size_t queued_now = 0;

    while (offset < frames) {
        size_t chunk = frames - offset;
        if (chunk > 1024) chunk = 1024;
        for (size_t i = 0; i < chunk; i++) {
            int32_t l = stereo[(offset + i) * 2];
            int32_t r = stereo[(offset + i) * 2 + 1];
            mono_buf[i] = (int16_t)((l + r) >> 1);
        }
        size_t bytes = chunk * 2;
        const uint8_t *src = (const uint8_t *)mono_buf;

        taskENTER_CRITICAL(&s_dl_mux);
        if (s_dl_cnt + bytes > DOWNLINK_BUF_SIZE) {
            size_t drop = (s_dl_cnt + bytes) - DOWNLINK_BUF_SIZE;
            if (drop & 1) drop++;
            if (drop > s_dl_cnt) drop = s_dl_cnt;
            s_dl_rd = (s_dl_rd + drop) % DOWNLINK_BUF_SIZE;
            s_dl_cnt -= drop;
        }
        size_t first = DOWNLINK_BUF_SIZE - s_dl_wr;
        if (first > bytes) first = bytes;
        memcpy(s_dl_buf + s_dl_wr, src, first);
        if (bytes > first) {
            memcpy(s_dl_buf, src + first, bytes - first);
        }
        s_dl_wr = (s_dl_wr + bytes) % DOWNLINK_BUF_SIZE;
        s_dl_cnt += bytes;
        queued_now = s_dl_cnt;
        taskEXIT_CRITICAL(&s_dl_mux);

        offset += chunk;
    }

    if (queued_now >= DOWNLINK_BATCH_BYTES && s_udp_tx_task_handle != NULL) {
        xTaskNotifyGive(s_udp_tx_task_handle);
    }
    return ESP_OK;
}

static esp_err_t uac_input_cb(uint8_t *buf, size_t len, size_t *bytes_read, void *arg) {
    (void)arg;
    if (!buf || len == 0) {
        if (bytes_read) *bytes_read = 0;
        return ESP_OK;
    }

    s_last_mic_tick = xTaskGetTickCount();
    if (!s_mic_active) {
        s_mic_active = true;
        s_status_dirty = true;
    }

    if (s_tone_frames_left > 0) {
        s_tone_frames_left--;
        s_stat_mic_out_ok++;
        int16_t *pcm = (int16_t *)buf;
        size_t samples = len / 2;
        for (size_t i = 0; i < samples; i++) {
            pcm[i] = k_sine96[s_tone_phase % 96];
            s_tone_phase++;
        }
        if (bytes_read) *bytes_read = len;
        return ESP_OK;
    }

    taskENTER_CRITICAL(&s_uplink_mux);
    if (!s_uplink_primed && s_uplink_cnt >= UPLINK_PREBUF_BYTES) {
        s_uplink_primed = true;
    }
    if (s_uplink_primed) {
        if (s_uplink_cnt > 11520 && s_uplink_cnt >= len + 2) {
            // Smoothly drop 1 sample per 10ms (+0.2% speed) to absorb clock drift without overflow clicks
            size_t first = UPLINK_BUF_SIZE - s_uplink_rd;
            if (first > len) first = len;
            memcpy(buf, s_uplink_buf + s_uplink_rd, first);
            if (len > first) {
                memcpy(buf + first, s_uplink_buf, len - first);
            }
            s_uplink_rd = (s_uplink_rd + len + 2) % UPLINK_BUF_SIZE;
            s_uplink_cnt -= (len + 2);
            s_stat_mic_out_ok++;
            taskEXIT_CRITICAL(&s_uplink_mux);
            if (bytes_read) *bytes_read = len;
            return ESP_OK;
        } else if (s_uplink_cnt < 3840 && len >= 4 && s_uplink_cnt >= len - 2) {
            // Smoothly repeat 1 sample per 10ms (-0.2% speed) to prevent underrun clicks
            size_t copy_len = len - 2;
            size_t first = UPLINK_BUF_SIZE - s_uplink_rd;
            if (first > copy_len) first = copy_len;
            memcpy(buf, s_uplink_buf + s_uplink_rd, first);
            if (copy_len > first) {
                memcpy(buf + first, s_uplink_buf, copy_len - first);
            }
            buf[len - 2] = buf[len - 4];
            buf[len - 1] = buf[len - 3];
            s_uplink_rd = (s_uplink_rd + copy_len) % UPLINK_BUF_SIZE;
            s_uplink_cnt -= copy_len;
            s_stat_mic_out_ok++;
            taskEXIT_CRITICAL(&s_uplink_mux);
            if (bytes_read) *bytes_read = len;
            return ESP_OK;
        } else if (s_uplink_cnt >= len) {
            size_t first = UPLINK_BUF_SIZE - s_uplink_rd;
            if (first > len) first = len;
            memcpy(buf, s_uplink_buf + s_uplink_rd, first);
            if (len > first) {
                memcpy(buf + first, s_uplink_buf, len - first);
            }
            s_uplink_rd = (s_uplink_rd + len) % UPLINK_BUF_SIZE;
            s_uplink_cnt -= len;
            s_stat_mic_out_ok++;
            taskEXIT_CRITICAL(&s_uplink_mux);
            if (bytes_read) *bytes_read = len;
            return ESP_OK;
        }
    }
    s_uplink_primed = false;
    s_stat_mic_out_empty++;
    taskEXIT_CRITICAL(&s_uplink_mux);

    memset(buf, 0, len);
    if (bytes_read) *bytes_read = len;
    return ESP_OK;
}

static void uac_set_mute_cb(uint32_t mute, void *arg) {
    (void)arg;
    s_uac_mute = mute;
    ESP_LOGI(TAG, "UAC mute=%lu", (unsigned long)mute);
}

static void uac_set_volume_cb(uint32_t volume, void *arg) {
    (void)arg;
    s_uac_volume = volume;
    ESP_LOGI(TAG, "UAC volume=%lu", (unsigned long)volume);
}

void tud_mount_cb(void) {
    s_usb_mounted = true;
    s_status_dirty = true;
    ESP_LOGI(TAG, "USB mounted");
}

void tud_umount_cb(void) {
    s_usb_mounted = false;
    s_spk_active = false;
    s_mic_active = false;
    s_status_dirty = true;
    ESP_LOGI(TAG, "USB unmounted");
}

void tud_suspend_cb(bool remote_wakeup_en) {
    (void)remote_wakeup_en;
    s_spk_active = false;
    s_mic_active = false;
    s_status_dirty = true;
    ESP_LOGI(TAG, "USB suspended");
}

void tud_resume_cb(void) {
    ESP_LOGI(TAG, "USB resumed");
}

// MARK: - Wi-Fi + mDNS

static void start_mdns_once(void) {
    if (s_mdns_started) return;
    if (mdns_init() == ESP_OK) {
        mdns_hostname_set(MDNS_NAME);
        mdns_instance_name_set(MDNS_NAME);
        mdns_txt_item_t txt[] = {
            {"mode", "usb"}
        };
        mdns_service_add(MDNS_NAME, "_droidcast-voice", "_tcp", TCP_PORT, txt, 1);
        s_mdns_started = true;
        ESP_LOGI(TAG, "mDNS started: _droidcast-voice._tcp port %d (mode=usb)", TCP_PORT);
    }
}

static void wifi_event_handler(void *arg, esp_event_base_t event_base, int32_t event_id, void *event_data) {
    (void)arg;
    if (event_base == WIFI_EVENT && event_id == WIFI_EVENT_STA_START) {
        esp_wifi_connect();
    } else if (event_base == WIFI_EVENT && event_id == WIFI_EVENT_STA_DISCONNECTED) {
        wifi_event_sta_disconnected_t *ev = (wifi_event_sta_disconnected_t *)event_data;
        ESP_LOGW(TAG, "Wi-Fi disconnected (reason=%d), reconnecting...", ev ? ev->reason : -1);
        esp_wifi_connect();
    } else if (event_base == IP_EVENT && event_id == IP_EVENT_STA_GOT_IP) {
        ip_event_got_ip_t *ev = (ip_event_got_ip_t *)event_data;
        ESP_LOGI(TAG, "GOT_IP: " IPSTR, IP2STR(&ev->ip_info.ip));
        start_mdns_once();
    }
}

static void init_wifi(void) {
    ESP_ERROR_CHECK(esp_netif_init());
    ESP_ERROR_CHECK(esp_event_loop_create_default());
    esp_netif_create_default_wifi_sta();

    wifi_init_config_t cfg = WIFI_INIT_CONFIG_DEFAULT();
    ESP_ERROR_CHECK(esp_wifi_init(&cfg));

    ESP_ERROR_CHECK(esp_event_handler_instance_register(WIFI_EVENT, ESP_EVENT_ANY_ID, &wifi_event_handler, NULL, NULL));
    ESP_ERROR_CHECK(esp_event_handler_instance_register(IP_EVENT, IP_EVENT_STA_GOT_IP, &wifi_event_handler, NULL, NULL));

    wifi_config_t wifi_config = {0};
    strncpy((char *)wifi_config.sta.ssid, WIFI_SSID, sizeof(wifi_config.sta.ssid) - 1);
    strncpy((char *)wifi_config.sta.password, WIFI_PASS, sizeof(wifi_config.sta.password) - 1);
    wifi_config.sta.threshold.authmode = WIFI_AUTH_WPA_WPA2_PSK;

    ESP_ERROR_CHECK(esp_wifi_set_mode(WIFI_MODE_STA));
    ESP_ERROR_CHECK(esp_wifi_set_config(WIFI_IF_STA, &wifi_config));
    ESP_ERROR_CHECK(esp_wifi_start());
    ESP_ERROR_CHECK(esp_wifi_set_ps(WIFI_PS_NONE));
}

// MARK: - UDP Audio Server (port 27190, 4:1 IMA-ADPCM @ 48kHz, 20ms packets)

static void udp_rx_task(void *arg) {
    (void)arg;
    int sock = socket(AF_INET, SOCK_DGRAM, IPPROTO_IP);
    if (sock < 0) {
        ESP_LOGE(TAG, "UDP socket() failed: errno=%d", errno);
        vTaskDelete(NULL);
        return;
    }

    int opt = 1;
    setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &opt, sizeof(opt));

    struct sockaddr_in addr = {0};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_ANY);
    addr.sin_port = htons(UDP_PORT);

    if (bind(sock, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        ESP_LOGE(TAG, "UDP bind() failed: errno=%d", errno);
        close(sock);
        vTaskDelete(NULL);
        return;
    }

    if (xSemaphoreTake(s_udp_mutex, portMAX_DELAY) == pdTRUE) {
        s_udp_sock = sock;
        xSemaphoreGive(s_udp_mutex);
    }
    ESP_LOGI(TAG, "UDP audio listening on port %d", UDP_PORT);

    static uint8_t rx_pkt[1024];
    static int16_t decoded_pcm[1024];

    while (1) {
        struct sockaddr_in from = {0};
        socklen_t from_len = sizeof(from);
        int n = recvfrom(sock, rx_pkt, sizeof(rx_pkt), 0, (struct sockaddr *)&from, &from_len);
        if (n < 6) {
            continue;
        }
        if (rx_pkt[0] != FRAME_MAGIC_0 || rx_pkt[1] != FRAME_MAGIC_1) {
            continue;
        }
        uint8_t type = rx_pkt[2];

        if (type == FRAME_TYPE_TONE_TEST) {
            s_tone_frames_left = 250; // ~2.5s @ 10ms UAC mic callback
            const char *ok_msg = "TONE_OK";
            sendto(sock, ok_msg, strlen(ok_msg), 0, (struct sockaddr *)&from, from_len);
            continue;
        }

        if (type == FRAME_TYPE_DIAG_REQ) {
            size_t ul_q = 0;
            taskENTER_CRITICAL(&s_uplink_mux);
            ul_q = s_uplink_cnt;
            taskEXIT_CRITICAL(&s_uplink_mux);
            char diag[320];
            int dn = snprintf(
                diag, sizeof(diag),
                "{\"mode\":\"usb\",\"usb\":%d,\"spk\":%d,\"mic\":%d,\"peer\":%d,\"dl\":%lu,\"tx\":%lu,\"ul\":%lu,\"pk\":%ld,\"mo\":%lu,\"me\":%lu,\"q\":%u}",
                s_usb_mounted ? 1 : 0,
                s_spk_active ? 1 : 0,
                s_mic_active ? 1 : 0,
                s_has_udp_peer ? 1 : 0,
                (unsigned long)s_stat_dl_in,
                (unsigned long)s_stat_udp_tx,
                (unsigned long)s_stat_ul_rx,
                (long)s_stat_ul_peak_max,
                (unsigned long)s_stat_mic_out_ok,
                (unsigned long)s_stat_mic_out_empty,
                (unsigned)ul_q
            );
            if (dn > 0) {
                if (dn >= (int)sizeof(diag)) dn = (int)sizeof(diag) - 1;
                sendto(sock, diag, (size_t)dn, 0, (struct sockaddr *)&from, from_len);
            }
            continue;
        }

        if (type == FRAME_TYPE_UDP_HELLO || type == FRAME_TYPE_UPLINK) {
            if (xSemaphoreTake(s_udp_mutex, pdMS_TO_TICKS(10)) == pdTRUE) {
                s_udp_peer = from;
                s_has_udp_peer = true;
                xSemaphoreGive(s_udp_mutex);
            }
        }

        if (type == FRAME_TYPE_UPLINK && n > 10) {
            size_t samples = adpcm_decode_block(rx_pkt + 6, (size_t)(n - 6), decoded_pcm, 1024);
            handle_uplink_samples(decoded_pcm, samples);
        }
    }
}

static void udp_tx_task(void *arg) {
    (void)arg;
    static uint8_t batch[DOWNLINK_BATCH_BYTES];
    static uint8_t udp_pkt[6 + 4 + 960];

    while (1) {
        ulTaskNotifyTake(pdTRUE, pdMS_TO_TICKS(20));

        if (!s_has_udp_peer || s_udp_sock < 0) {
            flush_downlink_buf();
            continue;
        }

        while (1) {
            bool got_batch = false;
            taskENTER_CRITICAL(&s_dl_mux);
            if (s_dl_cnt >= DOWNLINK_BATCH_BYTES) {
                size_t first = DOWNLINK_BUF_SIZE - s_dl_rd;
                if (first > DOWNLINK_BATCH_BYTES) first = DOWNLINK_BATCH_BYTES;
                memcpy(batch, s_dl_buf + s_dl_rd, first);
                if (DOWNLINK_BATCH_BYTES > first) {
                    memcpy(batch + first, s_dl_buf, DOWNLINK_BATCH_BYTES - first);
                }
                s_dl_rd = (s_dl_rd + DOWNLINK_BATCH_BYTES) % DOWNLINK_BUF_SIZE;
                s_dl_cnt -= DOWNLINK_BATCH_BYTES;
                got_batch = true;
            }
            taskEXIT_CRITICAL(&s_dl_mux);

            if (!got_batch) {
                break;
            }

            size_t sample_count = DOWNLINK_BATCH_BYTES / 2;
            uint16_t seq = s_udp_tx_seq++;
            udp_pkt[0] = FRAME_MAGIC_0;
            udp_pkt[1] = FRAME_MAGIC_1;
            udp_pkt[2] = FRAME_TYPE_DOWNLINK;
            udp_pkt[3] = 0x02; // 48kHz mono ADPCM
            udp_pkt[4] = (uint8_t)(seq & 0xFF);
            udp_pkt[5] = (uint8_t)((seq >> 8) & 0xFF);

            size_t enc_len = adpcm_encode_block((const int16_t *)batch, sample_count, udp_pkt + 6, &s_enc_state);

            struct sockaddr_in peer;
            int sock = -1;
            bool can_send = false;
            if (xSemaphoreTake(s_udp_mutex, pdMS_TO_TICKS(10)) == pdTRUE) {
                if (s_has_udp_peer && s_udp_sock >= 0) {
                    peer = s_udp_peer;
                    sock = s_udp_sock;
                    can_send = true;
                }
                xSemaphoreGive(s_udp_mutex);
            }
            if (can_send) {
                sendto(sock, udp_pkt, 6 + enc_len, 0, (struct sockaddr *)&peer, sizeof(peer));
                s_stat_udp_tx++;
            }
        }
    }
}

// MARK: - TCP Control & Status Server (port 27189)

static void tcp_status_task(void *arg) {
    (void)arg;
    TickType_t last_status_tick = 0;
    TickType_t last_audio_log_tick = 0;
    while (1) {
        TickType_t now = xTaskGetTickCount();
        bool usb_now = tud_mounted();
        bool mic_now = (s_last_mic_tick != 0) && ((now - s_last_mic_tick) < pdMS_TO_TICKS(300));
        bool spk_now = (s_last_spk_tick != 0) && ((now - s_last_spk_tick) < pdMS_TO_TICKS(400));

        if (usb_now != s_usb_mounted || mic_now != s_mic_active || spk_now != s_spk_active) {
            s_usb_mounted = usb_now;
            s_mic_active = mic_now;
            s_spk_active = spk_now;
            s_status_dirty = true;
            if (!mic_now) {
                flush_uplink_buf();
            }
        }

        if (s_client_sock >= 0 && (s_status_dirty || (now - last_status_tick) >= pdMS_TO_TICKS(2000))) {
            s_status_dirty = false;
            last_status_tick = now;
            send_status_frame();
        }
        if ((s_mic_active || s_spk_active) && (now - last_audio_log_tick) >= pdMS_TO_TICKS(2000)) {
            last_audio_log_tick = now;
            size_t ul_q = 0;
            taskENTER_CRITICAL(&s_uplink_mux);
            ul_q = s_uplink_cnt;
            taskEXIT_CRITICAL(&s_uplink_mux);
            int32_t peak = s_stat_ul_peak;
            s_stat_ul_peak = 0;
            ESP_LOGI(TAG, "USB usb=%d spk=%d mic=%d dl_in=%lu udp_tx=%lu | ul_rx=%lu peak=%ld mic_ok=%lu mic_empty=%lu q=%u",
                     s_usb_mounted ? 1 : 0,
                     s_spk_active ? 1 : 0,
                     s_mic_active ? 1 : 0,
                     (unsigned long)s_stat_dl_in,
                     (unsigned long)s_stat_udp_tx,
                     (unsigned long)s_stat_ul_rx,
                     (long)peak,
                     (unsigned long)s_stat_mic_out_ok,
                     (unsigned long)s_stat_mic_out_empty,
                     (unsigned)ul_q);
        }
        vTaskDelay(pdMS_TO_TICKS(20));
    }
}

static void tcp_server_task(void *arg) {
    (void)arg;
    enum {
        ST_MAGIC_0,
        ST_MAGIC_1,
        ST_TYPE,
        ST_FLAGS,
        ST_LEN_LO,
        ST_LEN_HI,
        ST_PAYLOAD,
        ST_CSUM
    };

    int listen_sock = socket(AF_INET, SOCK_STREAM, IPPROTO_IP);
    if (listen_sock < 0) {
        ESP_LOGE(TAG, "socket() failed: errno=%d", errno);
        vTaskDelete(NULL);
        return;
    }

    int opt = 1;
    setsockopt(listen_sock, SOL_SOCKET, SO_REUSEADDR, &opt, sizeof(opt));

    struct sockaddr_in addr = {0};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_ANY);
    addr.sin_port = htons(TCP_PORT);

    if (bind(listen_sock, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        ESP_LOGE(TAG, "bind() failed: errno=%d", errno);
        close(listen_sock);
        vTaskDelete(NULL);
        return;
    }

    if (listen(listen_sock, 2) != 0) {
        ESP_LOGE(TAG, "listen() failed: errno=%d", errno);
        close(listen_sock);
        vTaskDelete(NULL);
        return;
    }
    ESP_LOGI(TAG, "TCP server listening on port %d", TCP_PORT);

    static uint8_t f_payload[MAX_PAYLOAD_LEN];
    static int16_t tcp_decoded_pcm[1024];
    uint8_t rx_buf[512];

    while (1) {
        struct sockaddr_in client_addr;
        socklen_t socklen = sizeof(client_addr);
        int client = accept(listen_sock, (struct sockaddr *)&client_addr, &socklen);
        if (client < 0) {
            vTaskDelay(pdMS_TO_TICKS(100));
            continue;
        }

        int nodelay = 1;
        setsockopt(client, IPPROTO_TCP, TCP_NODELAY, &nodelay, sizeof(nodelay));

        if (xSemaphoreTake(s_sock_mutex, portMAX_DELAY) == pdTRUE) {
            if (s_client_sock >= 0) {
                close(s_client_sock);
            }
            s_client_sock = client;
            s_status_dirty = true;
            xSemaphoreGive(s_sock_mutex);
        }
        ESP_LOGI(TAG, "iPhone client connected");

        int st = ST_MAGIC_0;
        uint8_t f_type = 0, f_flags = 0, f_csum = 0;
        uint16_t f_len = 0, f_idx = 0;

        while (1) {
            int n = recv(client, rx_buf, sizeof(rx_buf), 0);
            if (n <= 0) {
                break;
            }
            for (int i = 0; i < n; i++) {
                uint8_t b = rx_buf[i];
                switch (st) {
                    case ST_MAGIC_0:
                        if (b == FRAME_MAGIC_0) st = ST_MAGIC_1;
                        break;
                    case ST_MAGIC_1:
                        if (b == FRAME_MAGIC_1) st = ST_TYPE;
                        else if (b != FRAME_MAGIC_0) st = ST_MAGIC_0;
                        break;
                    case ST_TYPE:
                        f_type = b;
                        f_csum = b;
                        st = ST_FLAGS;
                        break;
                    case ST_FLAGS:
                        f_flags = b;
                        f_csum ^= b;
                        st = ST_LEN_LO;
                        break;
                    case ST_LEN_LO:
                        f_len = b;
                        f_csum ^= b;
                        st = ST_LEN_HI;
                        break;
                    case ST_LEN_HI:
                        f_len |= ((uint16_t)b << 8);
                        f_csum ^= b;
                        if (f_len > MAX_PAYLOAD_LEN) {
                            st = ST_MAGIC_0;
                        } else if (f_len == 0) {
                            st = ST_CSUM;
                        } else {
                            f_idx = 0;
                            st = ST_PAYLOAD;
                        }
                        break;
                    case ST_PAYLOAD:
                        f_payload[f_idx++] = b;
                        f_csum ^= b;
                        if (f_idx >= f_len) {
                            st = ST_CSUM;
                        }
                        break;
                    case ST_CSUM:
                        if (b == f_csum) {
                            if (f_type == FRAME_TYPE_UPLINK && f_len > 0) {
                                if (f_flags & 0x02) {
                                    size_t samples = adpcm_decode_block(f_payload, f_len, tcp_decoded_pcm, 1024);
                                    handle_uplink_samples(tcp_decoded_pcm, samples);
                                } else {
                                    handle_uplink_samples((const int16_t *)f_payload, f_len / 2);
                                }
                            } else if (f_type == FRAME_TYPE_COMMAND && f_len >= 1) {
                                if (f_payload[0] == CMD_QUERY_STATUS) {
                                    s_status_dirty = true;
                                }
                            }
                        }
                        st = ST_MAGIC_0;
                        break;
                }
            }
        }

        if (xSemaphoreTake(s_sock_mutex, portMAX_DELAY) == pdTRUE) {
            if (s_client_sock == client) {
                close(client);
                s_client_sock = -1;
            }
            xSemaphoreGive(s_sock_mutex);
        }
        ESP_LOGI(TAG, "iPhone client disconnected");
    }
}

void app_main(void) {
    esp_err_t ret = nvs_flash_init();
    if (ret == ESP_ERR_NVS_NO_FREE_PAGES || ret == ESP_ERR_NVS_NEW_VERSION_FOUND) {
        nvs_flash_erase();
        nvs_flash_init();
    }

    s_sock_mutex  = xSemaphoreCreateMutex();
    s_udp_mutex   = xSemaphoreCreateMutex();

    init_wifi();

    uac_device_config_t uac_cfg = {
        .output_cb = uac_output_cb,
        .input_cb = uac_input_cb,
        .set_mute_cb = uac_set_mute_cb,
        .set_volume_cb = uac_set_volume_cb,
        .cb_ctx = NULL,
        .spk_itf_num = 1,
        .mic_itf_num = 2,
    };
    ESP_ERROR_CHECK(uac_device_init(&uac_cfg));
    ESP_LOGI(TAG, "USB Audio UAC device initialized (48kHz stereo spk + mono mic)");

    xTaskCreatePinnedToCore(tcp_status_task, "tcp_stat", 3072, NULL, 5, NULL, 0);
    xTaskCreatePinnedToCore(tcp_server_task, "tcp_srv", 6144, NULL, 8, NULL, 0);
    xTaskCreatePinnedToCore(udp_tx_task, "udp_tx", 4096, NULL, 8, &s_udp_tx_task_handle, 0);
    xTaskCreatePinnedToCore(udp_rx_task, "udp_rx", 4096, NULL, 8, NULL, 0);
}
