#ifndef CHATCINEMA_TD_JSON_BRIDGE_H
#define CHATCINEMA_TD_JSON_BRIDGE_H
// Public TDLib JSON C ABI declarations only. Link a reviewed target-native TDLib.
#ifdef __cplusplus
extern "C" {
#endif
void *td_json_client_create(void);
void td_json_client_send(void *client, const char *request);
const char *td_json_client_receive(void *client, double timeout);
const char *td_json_client_execute(void *client, const char *request);
void td_json_client_destroy(void *client);
#ifdef __cplusplus
}
#endif
#endif
