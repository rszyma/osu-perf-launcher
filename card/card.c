// Takes a sound card from the sound server while osu runs, and asks or sets what the card can do.
//
//   osu-perf-card take CARD       holds the card until it gets SIGTERM or its parent is gone
//   osu-perf-card rates CARD DEV  prints the lowest and the highest sample rate, "48000 192000"
//   osu-perf-card volume CARD DB  sets the volume, and prints the control which got it
//
// CARD and DEV are the numbers of ALSA.
//
// "take" uses org.freedesktop.ReserveDevice1, which WirePlumber and PulseAudio support:
// http://git.0pointer.net/reserve.git/tree/reserve.txt
// It prints "taken" once the card is reserved. The sound server closes it soon after that, and takes
// it back when the connection to D-Bus closes, so also after a crash.
#include <alsa/asoundlib.h>
#include <dbus/dbus.h>
#include <errno.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <unistd.h>

#define IFACE "org.freedesktop.ReserveDevice1"
// The highest priority means that the card is never given away.
#define PRIORITY INT32_MAX

enum { FAILED = 1, USAGE = 2 };

static void add_variant(DBusMessageIter *to, const char *name) {
  DBusMessageIter variant;
  if (strcmp(name, "Priority") == 0) {
    dbus_int32_t priority = PRIORITY;
    dbus_message_iter_open_container(to, DBUS_TYPE_VARIANT, "i", &variant);
    dbus_message_iter_append_basic(&variant, DBUS_TYPE_INT32, &priority);
  } else {
    const char *text = strcmp(name, "ApplicationName") == 0 ? "osu-perf" : "";
    dbus_message_iter_open_container(to, DBUS_TYPE_VARIANT, "s", &variant);
    dbus_message_iter_append_basic(&variant, DBUS_TYPE_STRING, &text);
  }
  dbus_message_iter_close_container(to, &variant);
}

static const char *const properties[] = {"Priority", "ApplicationName", "ApplicationDeviceName"};

static DBusHandlerResult on_message(DBusConnection *bus, DBusMessage *message, void *data) {
  (void)data;
  DBusMessage *reply;
  DBusMessageIter iter;
  const char *iface, *name;

  if (dbus_message_is_method_call(message, IFACE, "RequestRelease")) {
    // WirePlumber asks for the card right after it released it.
    dbus_bool_t released = FALSE;
    reply = dbus_message_new_method_return(message);
    dbus_message_append_args(reply, DBUS_TYPE_BOOLEAN, &released, DBUS_TYPE_INVALID);
  } else if (dbus_message_is_method_call(message, DBUS_INTERFACE_PROPERTIES, "Get") &&
             dbus_message_get_args(message, NULL, DBUS_TYPE_STRING, &iface, DBUS_TYPE_STRING, &name,
                                   DBUS_TYPE_INVALID)) {
    size_t i = 0, count = sizeof properties / sizeof *properties;
    while (i < count && strcmp(name, properties[i]) != 0) i++;
    if (i == count) {
      reply = dbus_message_new_error(message, DBUS_ERROR_UNKNOWN_PROPERTY, name);
    } else {
      reply = dbus_message_new_method_return(message);
      dbus_message_iter_init_append(reply, &iter);
      add_variant(&iter, name);
    }
  } else if (dbus_message_is_method_call(message, DBUS_INTERFACE_PROPERTIES, "GetAll")) {
    DBusMessageIter array, entry;
    reply = dbus_message_new_method_return(message);
    dbus_message_iter_init_append(reply, &iter);
    dbus_message_iter_open_container(&iter, DBUS_TYPE_ARRAY, "{sv}", &array);
    for (size_t i = 0; i < sizeof properties / sizeof *properties; i++) {
      dbus_message_iter_open_container(&array, DBUS_TYPE_DICT_ENTRY, NULL, &entry);
      dbus_message_iter_append_basic(&entry, DBUS_TYPE_STRING, &properties[i]);
      add_variant(&entry, properties[i]);
      dbus_message_iter_close_container(&array, &entry);
    }
    dbus_message_iter_close_container(&iter, &array);
  } else {
    return DBUS_HANDLER_RESULT_NOT_YET_HANDLED;
  }
  dbus_connection_send(bus, reply, NULL);
  dbus_message_unref(reply);
  return DBUS_HANDLER_RESULT_HANDLED;
}

// Prints who keeps the card.
static void print_owner(DBusConnection *bus, const char *service, const char *path) {
  const char *iface = IFACE, *property = "ApplicationName", *name = NULL;
  DBusMessage *call = dbus_message_new_method_call(service, path, DBUS_INTERFACE_PROPERTIES, "Get");
  dbus_message_append_args(call, DBUS_TYPE_STRING, &iface, DBUS_TYPE_STRING, &property, DBUS_TYPE_INVALID);
  DBusMessage *reply = dbus_connection_send_with_reply_and_block(bus, call, 1000, NULL);
  DBusMessageIter iter, variant;
  if (reply && dbus_message_iter_init(reply, &iter) && dbus_message_iter_get_arg_type(&iter) == DBUS_TYPE_VARIANT) {
    dbus_message_iter_recurse(&iter, &variant);
    if (dbus_message_iter_get_arg_type(&variant) == DBUS_TYPE_STRING) dbus_message_iter_get_basic(&variant, &name);
  }
  fprintf(stderr, "%s does not give the card away\n", name && *name ? name : "another program");
}

static int take(unsigned card) {
  pid_t parent = getppid();
  prctl(PR_SET_PDEATHSIG, SIGTERM);
  if (getppid() != parent) return FAILED;
  // Ctrl+C reaches all programs of the terminal, but osu still has to close the card.
  signal(SIGINT, SIG_IGN);
  signal(SIGQUIT, SIG_IGN);
  signal(SIGHUP, SIG_IGN);

  char service[64], path[64];
  snprintf(service, sizeof service, IFACE ".Audio%u", card);
  snprintf(path, sizeof path, "/org/freedesktop/ReserveDevice1/Audio%u", card);

  DBusError error = DBUS_ERROR_INIT;
  DBusConnection *bus = dbus_bus_get(DBUS_BUS_SESSION, &error);
  if (!bus) {
    fprintf(stderr, "no D-Bus session: %s\n", error.message);
    return FAILED;
  }
  static const DBusObjectPathVTable vtable = {.message_function = on_message};
  dbus_connection_register_object_path(bus, path, &vtable, NULL);

  if (dbus_bus_name_has_owner(bus, service, NULL)) {
    dbus_int32_t priority = PRIORITY;
    dbus_bool_t released = FALSE;
    DBusMessage *call = dbus_message_new_method_call(service, path, IFACE, "RequestRelease");
    dbus_message_append_args(call, DBUS_TYPE_INT32, &priority, DBUS_TYPE_INVALID);
    DBusMessage *reply = dbus_connection_send_with_reply_and_block(bus, call, 5000, NULL);
    if (reply) dbus_message_get_args(reply, NULL, DBUS_TYPE_BOOLEAN, &released, DBUS_TYPE_INVALID);
    // It can also be gone by now.
    if (!released && dbus_bus_name_has_owner(bus, service, NULL)) {
      print_owner(bus, service, path);
      return FAILED;
    }
  }
  // Replaces WirePlumber if it was faster to take the card back.
  int got = dbus_bus_request_name(bus, service, DBUS_NAME_FLAG_REPLACE_EXISTING | DBUS_NAME_FLAG_DO_NOT_QUEUE, &error);
  if (got != DBUS_REQUEST_NAME_REPLY_PRIMARY_OWNER) {
    fprintf(stderr, "cannot reserve the card: %s\n", dbus_error_is_set(&error) ? error.message : "another program was faster");
    return FAILED;
  }
  puts("taken");
  fflush(stdout);
  while (dbus_connection_read_write_dispatch(bus, -1)) {}
  return FAILED;
}

static int fail(const char *what, int error) {
  fprintf(stderr, "%s: %s\n", what, snd_strerror(error));
  return FAILED;
}

static int rates(unsigned card, unsigned device) {
  char name[32];
  snd_pcm_t *pcm;
  snd_pcm_hw_params_t *params;
  unsigned lowest, highest;
  int error;

  snprintf(name, sizeof name, "hw:%u,%u", card, device);
  if ((error = snd_pcm_open(&pcm, name, SND_PCM_STREAM_PLAYBACK, SND_PCM_NONBLOCK)) < 0) return fail(name, error);
  snd_pcm_hw_params_alloca(&params);
  if ((error = snd_pcm_hw_params_any(pcm, params)) < 0 ||
      (error = snd_pcm_hw_params_get_rate_min(params, &lowest, NULL)) < 0 ||
      (error = snd_pcm_hw_params_get_rate_max(params, &highest, NULL)) < 0)
    return fail(name, error);
  printf("%u %u\n", lowest, highest);
  snd_pcm_close(pcm);
  return 0;
}

// Whether a control has a playback volume of its own, and is on. Muted controls stay muted: also
// the inputs that HDA cards can mix into the output, such as Mic.
static int plays(snd_mixer_elem_t *elem) {
  if (!snd_mixer_selem_is_active(elem) || !snd_mixer_selem_has_playback_volume(elem) ||
      snd_mixer_selem_has_common_volume(elem))
    return 0;
  if (!snd_mixer_selem_has_playback_switch(elem)) return 1;
  for (int channel = 0; channel <= SND_MIXER_SCHN_LAST; channel++) {
    int on = 1;
    if (snd_mixer_selem_has_playback_channel(elem, channel)) snd_mixer_selem_get_playback_switch(elem, channel, &on);
    if (!on) return 0;
  }
  return 1;
}

// Master takes the level, or the first control if there is no Master. The others go to 0 dB.
static int volume(unsigned card, double db) {
  char name[32];
  snd_mixer_t *mixer;
  snd_mixer_elem_t *elem, *level = NULL;
  int error;

  snprintf(name, sizeof name, "hw:%u", card);
  if ((error = snd_mixer_open(&mixer, 0)) < 0 || (error = snd_mixer_attach(mixer, name)) < 0 ||
      (error = snd_mixer_selem_register(mixer, NULL, NULL)) < 0 || (error = snd_mixer_load(mixer)) < 0)
    return fail(name, error);
  for (elem = snd_mixer_first_elem(mixer); elem; elem = snd_mixer_elem_next(elem)) {
    if (!plays(elem)) continue;
    int master = strcmp(snd_mixer_selem_get_name(elem), "Master") == 0 && snd_mixer_selem_get_index(elem) == 0;
    if (!level || master) level = elem;
  }
  if (!level) {
    fprintf(stderr, "no volume control is on\n");
    return FAILED;
  }
  for (elem = snd_mixer_first_elem(mixer); elem; elem = snd_mixer_elem_next(elem))
    if (elem != level && plays(elem)) snd_mixer_selem_set_playback_dB_all(elem, 0, 0);
  if ((error = snd_mixer_selem_set_playback_dB_all(level, (long)(db * 100 + (db < 0 ? -0.5 : 0.5)), 0)) < 0)
    return fail(snd_mixer_selem_get_name(level), error);
  puts(snd_mixer_selem_get_name(level));
  snd_mixer_close(mixer);
  return 0;
}

static int number(const char *text, unsigned *value) {
  char *end;
  errno = 0;
  unsigned long parsed = strtoul(text, &end, 10);
  *value = parsed;
  return *text >= '0' && *text <= '9' && !*end && !errno && parsed < 1000;
}

int main(int argc, char **argv) {
  unsigned card, device;
  if (argc == 3 && strcmp(argv[1], "take") == 0 && number(argv[2], &card)) return take(card);
  if (argc == 4 && strcmp(argv[1], "rates") == 0 && number(argv[2], &card) && number(argv[3], &device))
    return rates(card, device);
  if (argc == 4 && strcmp(argv[1], "volume") == 0 && number(argv[2], &card)) {
    char *end;
    double db = strtod(argv[3], &end);
    if (end != argv[3] && !*end && db >= -200 && db <= 0) return volume(card, db);
  }
  fprintf(stderr, "usage: osu-perf-card take CARD | rates CARD DEVICE | volume CARD DB\n");
  return USAGE;
}
