#include <stdint.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>

#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "freertos/ringbuf.h"
#include "freertos/semphr.h"

#include "nvs.h"
#include "nvs_flash.h"
#include "driver/uart.h"

#include "esp_bt.h"
#include "esp_bt_main.h"
#include "esp_bt_device.h"
#include "esp_gap_bt_api.h"
#include "esp_hf_client_api.h"

#define BT_DEVICE_NAME        "remote-voice"
#define UART_PORT             UART_NUM_0
#define UART_BAUD             921600
#define FRAME_MAGIC_0         0xAA
#define FRAME_MAGIC_1         0x55
#define FRAME_TYPE_DOWNLINK   0x01
#define FRAME_TYPE_UPLINK     0x02
#define FRAME_TYPE_STATUS     0x03
#define FRAME_TYPE_COMMAND    0x04

#define CMD_ANSWER_CALL       0x01
#define CMD_HANGUP_CALL       0x02
#define CMD_QUERY_STATUS      0x03
#define CMD_REPAIR_DISCOVER   0x04

#define MAX_PAYLOAD_LEN       2048
#define RINGBUF_SIZE          16384
#define MAX_UPLINK_QUEUE      4800

static RingbufHandle_t s_downlink_rb = NULL;
static RingbufHandle_t s_uplink_rb   = NULL;
static SemaphoreHandle_t s_uart_tx_mutex = NULL;

static volatile bool s_bt_connected = false;
static volatile uint8_t s_audio_state = 0; // 0=none, 1=8kHz CVSD, 2=16kHz mSBC
static volatile uint8_t s_call_state = 0;  // 0=idle, 1=active
static volatile uint8_t s_call_setup = 0;  // 0=none, 1=incoming, 2=outgoing, 3=alerting
static volatile bool s_status_dirty = true;
static char s_caller_number[32] = {0};
static esp_bd_addr_t s_peer_bda = {0};
static bool s_has_peer_bda = false;

static void save_peer_bda_nvs(const esp_bd_addr_t bda) {
    nvs_handle_t h;
    if (nvs_open("hfp_cfg", NVS_READWRITE, &h) == ESP_OK) {
        nvs_set_blob(h, "peer_bda", bda, ESP_BD_ADDR_LEN);
        nvs_commit(h);
        nvs_close(h);
    }
}

static bool load_peer_bda_nvs(esp_bd_addr_t out_bda) {
    nvs_handle_t h;
    size_t len = ESP_BD_ADDR_LEN;
    bool ok = false;
    if (nvs_open("hfp_cfg", NVS_READONLY, &h) == ESP_OK) {
        if (nvs_get_blob(h, "peer_bda", out_bda, &len) == ESP_OK && len == ESP_BD_ADDR_LEN) {
            ok = true;
        }
        nvs_close(h);
    }
    return ok;
}

static void flush_ringbuffer(RingbufHandle_t rb) {
    if (!rb) return;
    size_t len = 0;
    void *item = NULL;
    while ((item = xRingbufferReceiveUpTo(rb, &len, 0, 1024)) != NULL) {
        vRingbufferReturnItem(rb, item);
    }
}

static void uart_send_frame(uint8_t type, uint8_t flags, const uint8_t *payload, uint16_t len) {
    if (len > MAX_PAYLOAD_LEN) return;
    uint8_t header[6] = {
        FRAME_MAGIC_0,
        FRAME_MAGIC_1,
        type,
        flags,
        (uint8_t)(len & 0xFF),
        (uint8_t)((len >> 8) & 0xFF)
    };
    uint8_t csum = type ^ flags ^ header[4] ^ header[5];
    for (uint16_t i = 0; i < len; i++) {
        csum ^= payload[i];
    }

    if (xSemaphoreTake(s_uart_tx_mutex, pdMS_TO_TICKS(50)) == pdTRUE) {
        uart_write_bytes(UART_PORT, (const char *)header, sizeof(header));
        if (len > 0 && payload != NULL) {
            uart_write_bytes(UART_PORT, (const char *)payload, len);
        }
        uart_write_bytes(UART_PORT, (const char *)&csum, 1);
        xSemaphoreGive(s_uart_tx_mutex);
    }
}

static void send_status_frame(void) {
    char json[192];
    int n = snprintf(
        json, sizeof(json),
        "{\"bt\":%d,\"audio\":%u,\"call\":%u,\"setup\":%u,\"num\":\"%s\"}",
        s_bt_connected ? 1 : 0,
        (unsigned)s_audio_state,
        (unsigned)s_call_state,
        (unsigned)s_call_setup,
        s_caller_number
    );
    if (n > 0) {
        if (n >= (int)sizeof(json)) n = (int)sizeof(json) - 1;
        uart_send_frame(FRAME_TYPE_STATUS, 0, (const uint8_t *)json, (uint16_t)n);
    }
}

static void bt_hf_incoming_cb(const uint8_t *buf, uint32_t len) {
    if (!buf || len == 0 || !s_downlink_rb) return;
    if (xRingbufferSend(s_downlink_rb, buf, len, 0) != pdTRUE) {
        // Drop oldest chunk to keep real-time audio flowing
        size_t dropped = 0;
        void *old = xRingbufferReceiveUpTo(s_downlink_rb, &dropped, 0, len);
        if (old) {
            vRingbufferReturnItem(s_downlink_rb, old);
        }
        xRingbufferSend(s_downlink_rb, buf, len, 0);
    }
    esp_hf_client_outgoing_data_ready();
}

static uint32_t bt_hf_outgoing_cb(uint8_t *buf, uint32_t len) {
    if (!buf || len == 0) return 0;
    uint32_t filled = 0;
    while (filled < len && s_uplink_rb) {
        size_t chunk_len = 0;
        void *item = xRingbufferReceiveUpTo(s_uplink_rb, &chunk_len, 0, len - filled);
        if (!item) break;
        memcpy(buf + filled, item, chunk_len);
        vRingbufferReturnItem(s_uplink_rb, item);
        filled += (uint32_t)chunk_len;
    }
    if (filled < len) {
        memset(buf + filled, 0, len - filled);
    }
    return len;
}

static void bt_app_gap_cb(esp_bt_gap_cb_event_t event, esp_bt_gap_cb_param_t *param) {
    switch (event) {
        case ESP_BT_GAP_AUTH_CMPL_EVT:
            break;
        case ESP_BT_GAP_CFM_REQ_EVT:
            esp_bt_gap_ssp_confirm_reply(param->cfm_req.bda, true);
            break;
        default:
            break;
    }
}

static void bt_hf_client_cb(esp_hf_client_cb_event_t event, esp_hf_client_cb_param_t *param) {
    switch (event) {
        case ESP_HF_CLIENT_CONNECTION_STATE_EVT:
            if (param->conn_stat.state == ESP_HF_CLIENT_CONNECTION_STATE_SLC_CONNECTED) {
                s_bt_connected = true;
                memcpy(s_peer_bda, param->conn_stat.remote_bda, ESP_BD_ADDR_LEN);
                s_has_peer_bda = true;
                save_peer_bda_nvs(s_peer_bda);
                esp_bt_gap_set_scan_mode(ESP_BT_CONNECTABLE, ESP_BT_NON_DISCOVERABLE);
                s_status_dirty = true;
            } else if (param->conn_stat.state == ESP_HF_CLIENT_CONNECTION_STATE_DISCONNECTED) {
                s_bt_connected = false;
                s_audio_state = 0;
                s_call_state = 0;
                s_call_setup = 0;
                s_caller_number[0] = '\0';
                flush_ringbuffer(s_downlink_rb);
                flush_ringbuffer(s_uplink_rb);
                esp_bt_gap_set_scan_mode(ESP_BT_CONNECTABLE, ESP_BT_GENERAL_DISCOVERABLE);
                s_status_dirty = true;
            }
            break;

        case ESP_HF_CLIENT_AUDIO_STATE_EVT:
            if (param->audio_stat.state == ESP_HF_CLIENT_AUDIO_STATE_CONNECTED_MSBC) {
                s_audio_state = 2;
            } else if (param->audio_stat.state == ESP_HF_CLIENT_AUDIO_STATE_CONNECTED) {
                s_audio_state = 1;
            } else {
                s_audio_state = 0;
            }
            flush_ringbuffer(s_downlink_rb);
            flush_ringbuffer(s_uplink_rb);
            s_status_dirty = true;
            break;

        case ESP_HF_CLIENT_CIND_CALL_EVT:
            s_call_state = (param->call.status == ESP_HF_CALL_STATUS_CALL_IN_PROGRESS) ? 1 : 0;
            if (s_call_state == 0 && s_call_setup == 0) {
                s_caller_number[0] = '\0';
            }
            s_status_dirty = true;
            break;

        case ESP_HF_CLIENT_CIND_CALL_SETUP_EVT:
            switch (param->call_setup.status) {
                case ESP_HF_CALL_SETUP_STATUS_INCOMING: s_call_setup = 1; break;
                case ESP_HF_CALL_SETUP_STATUS_OUTGOING_DIALING: s_call_setup = 2; break;
                case ESP_HF_CALL_SETUP_STATUS_OUTGOING_ALERTING: s_call_setup = 3; break;
                default:
                    s_call_setup = 0;
                    if (s_call_state == 0) {
                        s_caller_number[0] = '\0';
                    }
                    break;
            }
            s_status_dirty = true;
            break;

        case ESP_HF_CLIENT_CLIP_EVT:
            if (param->clip.number) {
                size_t j = 0;
                for (size_t i = 0; param->clip.number[i] != '\0' && j < sizeof(s_caller_number) - 1; i++) {
                    char c = param->clip.number[i];
                    if ((c >= '0' && c <= '9') || c == '+' || c == '*' || c == '#' || c == '-') {
                        s_caller_number[j++] = c;
                    }
                }
                s_caller_number[j] = '\0';
                s_status_dirty = true;
            }
            break;

        default:
            break;
    }
}

static void handle_command(const uint8_t *payload, uint16_t len) {
    if (len < 1) return;
    switch (payload[0]) {
        case CMD_ANSWER_CALL:
            esp_hf_client_answer_call();
            break;
        case CMD_HANGUP_CALL:
            esp_hf_client_reject_call();
            break;
        case CMD_QUERY_STATUS:
            s_status_dirty = true;
            break;
        case CMD_REPAIR_DISCOVER:
            if (s_bt_connected && s_has_peer_bda) {
                esp_hf_client_disconnect(s_peer_bda);
            }
            esp_bt_gap_set_scan_mode(ESP_BT_CONNECTABLE, ESP_BT_GENERAL_DISCOVERABLE);
            break;
        default:
            break;
    }
}

static void uart_tx_task(void *arg) {
    TickType_t last_status_tick = 0;
    while (1) {
        bool sent_audio = false;
        if (s_downlink_rb) {
            size_t len = 0;
            void *item = xRingbufferReceiveUpTo(s_downlink_rb, &len, pdMS_TO_TICKS(10), 480);
            if (item) {
                uint8_t flags = (s_audio_state == 2) ? 0x01 : 0x00;
                uart_send_frame(FRAME_TYPE_DOWNLINK, flags, (const uint8_t *)item, (uint16_t)len);
                vRingbufferReturnItem(s_downlink_rb, item);
                sent_audio = true;
            }
        } else {
            vTaskDelay(pdMS_TO_TICKS(10));
        }

        TickType_t now = xTaskGetTickCount();
        if (s_status_dirty || (now - last_status_tick) >= pdMS_TO_TICKS(2000)) {
            s_status_dirty = false;
            last_status_tick = now;
            send_status_frame();
        }
        if (!sent_audio) {
            taskYIELD();
        }
    }
}

static void uart_rx_task(void *arg) {
    enum {
        ST_MAGIC_0,
        ST_MAGIC_1,
        ST_TYPE,
        ST_FLAGS,
        ST_LEN_LO,
        ST_LEN_HI,
        ST_PAYLOAD,
        ST_CSUM
    } st = ST_MAGIC_0;

    uint8_t f_type = 0, f_flags = 0, f_csum = 0;
    (void)f_flags;
    uint16_t f_len = 0, f_idx = 0;
    static uint8_t f_payload[MAX_PAYLOAD_LEN];
    uint8_t rx_buf[512];

    while (1) {
        int n = uart_read_bytes(UART_PORT, rx_buf, sizeof(rx_buf), pdMS_TO_TICKS(20));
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
                        if (f_type == FRAME_TYPE_UPLINK && f_len > 0 && s_uplink_rb) {
                            size_t free_sz = xRingbufferGetCurFreeSize(s_uplink_rb);
                            size_t used_sz = (RINGBUF_SIZE > free_sz) ? (RINGBUF_SIZE - free_sz) : 0;
                            if (used_sz > MAX_UPLINK_QUEUE) {
                                flush_ringbuffer(s_uplink_rb);
                            }
                            xRingbufferSend(s_uplink_rb, f_payload, f_len, 0);
                            if (s_audio_state > 0) {
                                esp_hf_client_outgoing_data_ready();
                            }
                        } else if (f_type == FRAME_TYPE_COMMAND) {
                            handle_command(f_payload, f_len);
                        }
                    }
                    st = ST_MAGIC_0;
                    break;
            }
        }
    }
}

void app_main(void) {
    esp_err_t ret = nvs_flash_init();
    if (ret == ESP_ERR_NVS_NO_FREE_PAGES || ret == ESP_ERR_NVS_NEW_VERSION_FOUND) {
        nvs_flash_erase();
        nvs_flash_init();
    }

    uart_config_t uart_cfg = {
        .baud_rate = UART_BAUD,
        .data_bits = UART_DATA_8_BITS,
        .parity = UART_PARITY_DISABLE,
        .stop_bits = UART_STOP_BITS_1,
        .flow_ctrl = UART_HW_FLOWCTRL_DISABLE,
        .source_clk = UART_SCLK_DEFAULT,
    };
    uart_driver_install(UART_PORT, 8192, 8192, 0, NULL, 0);
    uart_param_config(UART_PORT, &uart_cfg);

    s_downlink_rb = xRingbufferCreate(RINGBUF_SIZE, RINGBUF_TYPE_BYTEBUF);
    s_uplink_rb   = xRingbufferCreate(RINGBUF_SIZE, RINGBUF_TYPE_BYTEBUF);
    s_uart_tx_mutex = xSemaphoreCreateMutex();

    esp_bt_controller_mem_release(ESP_BT_MODE_BLE);
    esp_bt_controller_config_t bt_cfg = BT_CONTROLLER_INIT_CONFIG_DEFAULT();
    esp_bt_controller_init(&bt_cfg);
    esp_bt_controller_enable(ESP_BT_MODE_CLASSIC_BT);

    esp_bluedroid_init();
    esp_bluedroid_enable();

    esp_bt_gap_set_device_name(BT_DEVICE_NAME);

    esp_bt_cod_t cod = {
        .major = ESP_BT_COD_MAJOR_DEV_AV,
        .minor = 0x02, // Hands-Free
        .service = ESP_BT_COD_SRVC_AUDIO | ESP_BT_COD_SRVC_RENDERING
    };
    esp_bt_gap_set_cod(cod, ESP_BT_SET_COD_ALL);

    esp_bt_sp_param_t param_type = ESP_BT_SP_IOCAP_MODE;
    esp_bt_io_cap_t iocap = ESP_BT_IO_CAP_NONE;
    esp_bt_gap_set_security_param(param_type, &iocap, sizeof(uint8_t));
    esp_bt_gap_register_callback(bt_app_gap_cb);

    esp_hf_client_register_callback(bt_hf_client_cb);
    esp_hf_client_init();
    esp_hf_client_register_data_callback(bt_hf_incoming_cb, bt_hf_outgoing_cb);

    esp_bt_gap_set_scan_mode(ESP_BT_CONNECTABLE, ESP_BT_GENERAL_DISCOVERABLE);

    xTaskCreate(uart_tx_task, "uart_tx", 4096, NULL, 10, NULL);
    xTaskCreate(uart_rx_task, "uart_rx", 4096, NULL, 10, NULL);

    if (load_peer_bda_nvs(s_peer_bda)) {
        s_has_peer_bda = true;
        vTaskDelay(pdMS_TO_TICKS(1500));
        if (!s_bt_connected) {
            esp_hf_client_connect(s_peer_bda);
        }
    }
}
