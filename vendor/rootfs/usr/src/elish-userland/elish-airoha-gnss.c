// SPDX-License-Identifier: GPL-3.0-or-later
/*
 * elish-airoha-gnss - Airoha AG3335 GNSS helper for Xiaomi Pad 5 Pro (elish)
 *
 * The AG3335 is powered through /dev/airoha_gps (GPIO46 LDO + GPIO158 enable)
 * and talks NMEA over /dev/ttyHS1 (QUP0 SE5, 4-wire UART).  This tool provides:
 *   --daemon      power the receiver, read NMEA and serve it on a Unix socket
 *                 for GeoClue's [network-nmea] nmea-socket source
 *   --probe       non-destructive NMEA/BROM probe across common baud rates
 *   --no-write    BROM/DA handshake and flash report only (never writes flash)
 *   --provision   write firmware files to the GNSS flash (needs --confirm-write)
 *   --ensure-firmware  probe the receiver and auto-provision from BROM when blank
 *   --power-on / --power-off
 *
 * Firmware files are installed under /usr/lib/firmware/airoha by the package:
 *   slave_da_UART.bin, ag3335_bootloader.bin, gnss_demo.bin, gnss_config.bin
 *
 * The BROM/DA download sequence follows the AG3335 upgrade protocol documented
 * by Quectel and the public GPL-3.0-or-later airoha-download implementation.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/un.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

#define AIROHA_GPS_POWER_CTRL		0xc0ad
#define AIROHA_GPS_HOST_WAKEUP_CTRL	0xc0ae
#define AIROHA_GPS_GET_DCXO_TYPE	0xc0af

#define DEFAULT_TTY		"/dev/ttyHS1"
#define DEFAULT_POWER_DEV	"/dev/airoha_gps"
#define DEFAULT_SOCKET		"/run/elish-airoha-gnss/nmea.sock"
#define DEFAULT_FIRMWARE_DIR	"/usr/lib/firmware/airoha"
#define DEFAULT_BAUD		921600

#define DA_ADDRESS		0x04204000u
#define PARTITION_TABLE_ADDRESS	0x08000000u
#define BOOTLOADER_ADDRESS	0x08003000u
#define FIRMWARE_ADDRESS	0x08013000u
#define CONFIG_ADDRESS		0x083ff000u
#define FORMAT_BEGIN		0x08000000u
#define FORMAT_LENGTH		0x00400000u
#define PACKET_SIZE		4096

#define MAX_CLIENTS		16
#define NMEA_MAX		256
#define DIAG_MAX		1024

enum mode {
	MODE_NONE,
	MODE_DAEMON,
	MODE_PROBE,
	MODE_NO_WRITE,
	MODE_PROVISION,
	MODE_ENSURE_FIRMWARE,
	MODE_POWER_ON,
	MODE_POWER_OFF,
};

struct options {
	enum mode mode;
	const char *tty;
	const char *power_dev;
	const char *socket_path;
	const char *firmware_dir;
	const char *bauds;
	int baud;
	int seconds;
	int settle;
	int wait_seconds;
	int idle_timeout;
	int wake;
	bool power;
	bool keep_power;
	bool rtscts;
	bool format;
	bool bootloader_only;
	bool confirm_write;
	bool verbose;
};

struct flash_info {
	unsigned int manufacturer;
	unsigned int device1;
	unsigned int device2;
	uint32_t mount;
	uint32_t base;
	uint32_t size;
};

struct client {
	int fd;
};

struct daemon_state {
	int tty_fd;
	int listen_fd;
	struct client clients[MAX_CLIENTS];
	char line[NMEA_MAX];
	size_t line_len;
	bool in_sentence;
	char diag[DIAG_MAX];
	size_t diag_len;
	bool first_sentence;
	bool first_fix;
	unsigned long sentences;
	unsigned long forwarded;
	struct timespec start;
};

static int tty_fd = -1;
static int power_fd = -1;
static bool verbose_flag;
static volatile sig_atomic_t stop_requested;

static void log_msg(const char *fmt, ...) __attribute__((format(printf, 1, 2)));

static double now_seconds(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

static void log_msg(const char *fmt, ...)
{
	va_list ap;

	fprintf(stderr, "elish-airoha-gnss: ");
	va_start(ap, fmt);
	vfprintf(stderr, fmt, ap);
	va_end(ap);
	fprintf(stderr, "\n");
}

static void die(const char *what)
{
	log_msg("%s: %s", what, errno ? strerror(errno) : "failed");
	exit(2);
}

static void signal_handler(int sig)
{
	(void)sig;
	stop_requested = 1;
}

static void put_be16(unsigned char *p, unsigned int v)
{
	p[0] = v >> 8;
	p[1] = v;
}

static void put_be32(unsigned char *p, uint32_t v)
{
	p[0] = v >> 24;
	p[1] = v >> 16;
	p[2] = v >> 8;
	p[3] = v;
}

static unsigned int get_be16(const unsigned char *p)
{
	return ((unsigned int)p[0] << 8) | p[1];
}

static uint32_t get_be32(const unsigned char *p)
{
	return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) |
	       ((uint32_t)p[2] << 8) | p[3];
}

static int write_all(int fd, const void *buf, size_t len)
{
	const unsigned char *p = buf;
	size_t done = 0;

	while (done < len) {
		ssize_t r = write(fd, p + done, len - done);

		if (r < 0) {
			if (errno == EINTR)
				continue;
			return -1;
		}
		done += (size_t)r;
	}
	return 0;
}

static int read_exact(int fd, void *buf, size_t len, int timeout_ms)
{
	unsigned char *p = buf;
	size_t done = 0;
	double deadline = now_seconds() + timeout_ms / 1000.0;

	while (done < len) {
		struct pollfd pfd = { .fd = fd, .events = POLLIN };
		double left = deadline - now_seconds();
		int ready;
		ssize_t r;

		if (left <= 0)
			return -1;
		ready = poll(&pfd, 1, (int)(left * 1000) + 1);
		if (ready < 0) {
			if (errno == EINTR)
				continue;
			return -1;
		}
		if (ready == 0)
			continue;
		if (pfd.revents & (POLLERR | POLLHUP | POLLNVAL))
			return -1;
		r = read(fd, p + done, len - done);
		if (r < 0) {
			if (errno == EINTR || errno == EAGAIN)
				continue;
			return -1;
		}
		if (r == 0)
			continue;
		done += (size_t)r;
	}
	return 0;
}

static int expect_bytes(int fd, const void *want, size_t len, int timeout_ms,
			const char *what)
{
	unsigned char got[64];
	size_t i;

	if (len > sizeof(got))
		return -1;
	if (read_exact(fd, got, len, timeout_ms) < 0) {
		log_msg("%s: no response", what);
		return -1;
	}
	if (memcmp(got, want, len) != 0) {
		log_msg("%s: response mismatch (expected %02x, got %02x)",
			what, ((const unsigned char *)want)[0], got[0]);
		if (verbose_flag) {
			fprintf(stderr, "  expected:");
			for (i = 0; i < len; i++)
				fprintf(stderr, " %02x",
					((const unsigned char *)want)[i]);
			fprintf(stderr, " got:");
			for (i = 0; i < len; i++)
				fprintf(stderr, " %02x", got[i]);
			fprintf(stderr, "\n");
		}
		return -1;
	}
	return 0;
}

static speed_t baud_to_speed(int baud)
{
	switch (baud) {
	case 9600: return B9600;
	case 19200: return B19200;
	case 38400: return B38400;
	case 57600: return B57600;
	case 115200: return B115200;
	case 230400: return B230400;
	case 460800: return B460800;
	case 921600: return B921600;
	default: return 0;
	}
}

static int configure_tty(int fd, speed_t speed, bool rtscts)
{
	struct termios tio;

	if (tcgetattr(fd, &tio) < 0)
		return -1;
	cfmakeraw(&tio);
	tio.c_cflag |= CLOCAL | CREAD;
	if (rtscts)
		tio.c_cflag |= CRTSCTS;
	else
		tio.c_cflag &= ~CRTSCTS;
	tio.c_cc[VMIN] = 0;
	tio.c_cc[VTIME] = 0;
	if (cfsetispeed(&tio, speed) < 0 || cfsetospeed(&tio, speed) < 0)
		return -1;
	if (tcsetattr(fd, TCSANOW, &tio) < 0)
		return -1;
	return 0;
}

static int open_tty(const char *path, int baud, bool rtscts, bool nonblock)
{
	speed_t speed = baud_to_speed(baud);
	int fd;

	if (!speed) {
		log_msg("unsupported baud rate: %d", baud);
		return -1;
	}
	fd = open(path, O_RDWR | O_NOCTTY | O_CLOEXEC);
	if (fd < 0)
		return -1;
	if (configure_tty(fd, speed, rtscts) < 0) {
		close(fd);
		return -1;
	}
	tcflush(fd, TCIOFLUSH);
	if (nonblock) {
		int fl = fcntl(fd, F_GETFL, 0);

		if (fl < 0 || fcntl(fd, F_SETFL, fl | O_NONBLOCK) < 0) {
			close(fd);
			return -1;
		}
	}
	return fd;
}

static void set_tty_speed(int fd, speed_t speed)
{
	struct termios tio;

	if (tcgetattr(fd, &tio) < 0)
		die("tcgetattr");
	cfmakeraw(&tio);
	tio.c_cflag |= CLOCAL | CREAD;
	tio.c_cflag &= ~CRTSCTS;
	tio.c_cc[VMIN] = 0;
	tio.c_cc[VTIME] = 0;
	if (cfsetispeed(&tio, speed) < 0 || cfsetospeed(&tio, speed) < 0)
		die("cfsetispeed");
	if (tcsetattr(fd, TCSANOW, &tio) < 0)
		die("tcsetattr");
}

static int power_open(const char *path)
{
	int fd = open(path, O_RDWR | O_CLOEXEC);

	if (fd < 0)
		return -1;
	return fd;
}

static int power_set(int fd, bool on)
{
	return ioctl(fd, AIROHA_GPS_POWER_CTRL, on ? 1UL : 0UL);
}

static int power_wake(int fd, bool on)
{
	return ioctl(fd, AIROHA_GPS_HOST_WAKEUP_CTRL, on ? 1UL : 0UL);
}

static void power_cycle(const struct options *opts)
{
	if (!opts->power)
		return;
	if (power_set(power_fd, false) < 0)
		die("power off");
	usleep(100000);
	if (power_set(power_fd, true) < 0)
		die("power on");
	if (opts->wake >= 0 && power_wake(power_fd, opts->wake != 0) < 0)
		die("host wakeup");
}

static void power_off_if_needed(const struct options *opts)
{
	if (power_fd >= 0 && opts->power && !opts->keep_power) {
		if (power_set(power_fd, false) < 0)
			log_msg("power off failed: %s", strerror(errno));
	}
}

static bool nmea_checksum_ok(const char *s, size_t len)
{
	size_t i;
	unsigned int x = 0;
	unsigned int want;
	const char *star;
	char hex[3];

	if (len < 9 || s[0] != '$')
		return false;
	star = memchr(s + 1, '*', len - 1);
	if (!star || (size_t)(star - s) + 3 != len)
		return false;
	for (i = 1; i < (size_t)(star - s); i++) {
		if ((unsigned char)s[i] < 0x20 || (unsigned char)s[i] > 0x7e)
			return false;
		x ^= (unsigned char)s[i];
	}
	hex[0] = star[1];
	hex[1] = star[2];
	hex[2] = '\0';
	want = (unsigned int)strtoul(hex, NULL, 16);
	return x == want;
}

static bool is_nmea_sentence(const char *s, size_t len)
{
	static const char talkers[][3] = {
		"GN", "GP", "GL", "GA", "GB", "BD", "GQ", "GI"
	};
	size_t i;

	if (!nmea_checksum_ok(s, len))
		return false;
	if (len < 9 || s[0] != '$')
		return false;
	for (i = 0; i < sizeof(talkers) / sizeof(talkers[0]); i++) {
		if (s[1] == talkers[i][0] && s[2] == talkers[i][1]) {
			for (size_t j = 3; j < 6; j++) {
				if (s[j] < 'A' || s[j] > 'Z')
					return false;
			}
			return true;
		}
	}
	return false;
}

static bool probe_handle_text(struct options *opts)
{
	char *copy = strdup(opts->bauds);
	char *save = NULL;
	char *tok;
	bool any = false;

	if (!copy)
		die("strdup");
	for (tok = strtok_r(copy, ",", &save); tok;
	     tok = strtok_r(NULL, ",", &save)) {
		int baud = atoi(tok);
		speed_t speed = baud_to_speed(baud);
		unsigned char buf[4096];
		size_t total = 0;
		char text[8192];
		size_t text_len = 0;
		bool nmea = false;
		bool pair = false;
		double deadline;

		if (!speed) {
			log_msg("skipping unsupported baud %d", baud);
			continue;
		}
		tty_fd = open_tty(opts->tty, baud, opts->rtscts, false);
		if (tty_fd < 0)
			die("open tty");
		log_msg("probe %s at %d baud for %d s", opts->tty, baud, opts->seconds);
		/* Airoha AG3335 stays silent until woken and powered on. */
		for (int i = 0; i < 5; i++) {
			write_all(tty_fd, "$PAIR382,1*2E\r\n", 15);
			usleep(100000);
		}
		write_all(tty_fd, "$PAIR002*38\r\n", 13);
		deadline = now_seconds() + opts->seconds;
		while (now_seconds() < deadline) {
			struct pollfd pfd = { .fd = tty_fd, .events = POLLIN };
			int left = (int)((deadline - now_seconds()) * 1000);
			ssize_t r;

			if (left <= 0)
				break;
			if (poll(&pfd, 1, left) <= 0)
				continue;
			r = read(tty_fd, buf, sizeof(buf));
			if (r <= 0) {
				if (r < 0 && errno != EINTR && errno != EAGAIN)
					break;
				continue;
			}
			total += (size_t)r;
			for (ssize_t i = 0; i < r; i++) {
				unsigned char c = buf[i];

				if (text_len + 1 < sizeof(text) &&
				    (c == '\n' || c == '\r' ||
				     (c >= 0x20 && c < 0x7f)))
					text[text_len++] = c == '\r' ? '\n' : c;
				if (c == '$') {
					/* Cheap check: capture current sentence in text */
				}
			}
			if (verbose_flag) {
				fprintf(stderr, "rx:");
				for (ssize_t i = 0; i < r; i++)
					fprintf(stderr, " %02x", buf[i]);
				fprintf(stderr, "\n");
			}
		}
		text[text_len] = '\0';
		/* Detect valid NMEA sentences in the printable window */
		{
			char *p = text;

			while ((p = strchr(p, '$')) != NULL) {
				char *end = strpbrk(p, "\r\n");
				size_t len;

				if (!end)
					break;
				len = (size_t)(end - p);
				if (nmea_checksum_ok(p, len)) {
					if (len >= 6 && strncmp(p, "$PAIR", 5) == 0) {
						pair = true;
					} else if (is_nmea_sentence(p, len)) {
						nmea = true;
						if (verbose_flag)
							fprintf(stderr, "NMEA: %.*s\n", (int)len, p);
					}
				}
				p = end + 1;
			}
		}
		log_msg("baud %d: %zu byte(s)%s%s", baud, total,
			nmea ? ", NMEA detected" : ", no NMEA",
			pair ? " ($PAIR)" : "");
		if (nmea) {
			any = true;
			/* Ask AG3335 main firmware for identification */
			if (write_all(tty_fd, "$PAIR021*39\r\n", 13) == 0) {
				char resp[256];
				size_t rl = 0;
				double until = now_seconds() + 1.0;

				while (now_seconds() < until) {
					if (read_exact(tty_fd, resp + rl, 1, 200) < 0)
						break;
					if (rl + 1 < sizeof(resp)) {
						rl++;
						if (resp[rl - 1] == '\n')
							break;
					}
				}
				if (rl > 0) {
					resp[rl] = '\0';
					if (strstr(resp, "PAIR021"))
						log_msg("PAIR021 response: %s", resp);
				}
			}
		}
		if (verbose_flag && text_len > 0)
			fprintf(stderr, "text preview: %s\n", text);
		close(tty_fd);
		tty_fd = -1;
	}
	free(copy);
	if (!any)
		log_msg("no NMEA received; receiver may need firmware provisioning");
	return any;
}

static int probe_mode(struct options *opts)
{
	if (opts->power) {
		power_fd = power_open(opts->power_dev);
		if (power_fd < 0)
			die("open power device");
		{
			long dcxo = ioctl(power_fd, AIROHA_GPS_GET_DCXO_TYPE, 0);

			if (dcxo < 0)
				log_msg("DCXO type: read failed (%s)", strerror(errno));
			else
				log_msg("DCXO type: %ld", dcxo);
		}
		power_cycle(opts);
		if (opts->settle > 0)
			sleep((unsigned int)opts->settle);
	}
	{
		bool found = probe_handle_text(opts);

		power_off_if_needed(opts);
		if (power_fd >= 0)
			close(power_fd);
		return found ? 0 : 1;
	}
}

static unsigned char *load_file(const char *dir, const char *name, size_t *len)
{
	char path[512];
	struct stat st;
	unsigned char *buf;
	FILE *f;

	if (snprintf(path, sizeof(path), "%s/%s", dir, name) >= (int)sizeof(path)) {
		log_msg("firmware path too long: %s/%s", dir, name);
		return NULL;
	}
	f = fopen(path, "rb");
	if (!f) {
		log_msg("missing firmware file: %s (%s)", path, strerror(errno));
		return NULL;
	}
	if (fstat(fileno(f), &st) < 0 || st.st_size <= 0 ||
	    st.st_size > 64 * 1024 * 1024) {
		log_msg("invalid firmware file: %s", path);
		fclose(f);
		return NULL;
	}
	*len = (size_t)st.st_size;
	buf = malloc(*len);
	if (!buf)
		die("malloc");
	if (fread(buf, 1, *len, f) != *len) {
		log_msg("short read: %s", path);
		free(buf);
		fclose(f);
		return NULL;
	}
	fclose(f);
	if (verbose_flag)
		log_msg("loaded %s (%zu bytes)", path, *len);
	return buf;
}

static void send_u8(unsigned char b)
{
	if (write_all(tty_fd, &b, 1) < 0)
		die("write tty");
}

static void send_be32(uint32_t v)
{
	unsigned char b[4];

	put_be32(b, v);
	if (write_all(tty_fd, b, 4) < 0)
		die("write tty");
}

static void send_be16(unsigned int v)
{
	unsigned char b[2];

	put_be16(b, v);
	if (write_all(tty_fd, b, 2) < 0)
		die("write tty");
}

static void echo_u8(unsigned char b, const char *what)
{
	unsigned char want = b;

	send_u8(b);
	if (expect_bytes(tty_fd, &want, 1, 2000, what) < 0)
		exit(1);
}

static void echo_be32(uint32_t v, const char *what)
{
	unsigned char want[4];

	put_be32(want, v);
	send_be32(v);
	if (expect_bytes(tty_fd, want, 4, 2000, what) < 0)
		exit(1);
}

static void echo_be16(unsigned int v, const char *what)
{
	unsigned char want[2];

	put_be16(want, v);
	send_be16(v);
	if (expect_bytes(tty_fd, want, 2, 2000, what) < 0)
		exit(1);
}

static void check_status(const char *what)
{
	unsigned char s[2];

	if (read_exact(tty_fd, s, 2, 2000) < 0) {
		log_msg("%s: no BROM status", what);
		exit(1);
	}
	if (get_be16(s) == 0x1000) {
		log_msg("%s: BROM error 0x1000", what);
		exit(1);
	}
}

static void handshake(void)
{
	unsigned char got = 0;
	bool synced = false;

	log_msg("BROM handshake");
	for (int i = 0; i < 400 && !synced; i++) {
		send_u8(0xa0);
		if (read_exact(tty_fd, &got, 1, 100) == 0 && got == 0x5f)
			synced = true;
	}
	if (!synced) {
		log_msg("handshake failed: no 0x5f response");
		exit(1);
	}
	send_u8(0x0a);
	if (read_exact(tty_fd, &got, 1, 2000) < 0 || got != 0xf5) {
		log_msg("handshake 0x0a: expected 0xf5");
		exit(1);
	}
	send_u8(0x50);
	if (read_exact(tty_fd, &got, 1, 2000) < 0 || got != 0xaf) {
		log_msg("handshake 0x50: expected 0xaf");
		exit(1);
	}
	send_u8(0x05);
	if (read_exact(tty_fd, &got, 1, 2000) < 0 || got != 0xfa) {
		log_msg("handshake 0x05: expected 0xfa");
		exit(1);
	}
}

static void disable_wdt(void)
{
	log_msg("disable watchdog");
	echo_u8(0xd2, "watchdog command");
	echo_be32(0xa2080000u, "watchdog address");
	echo_be32(0x00000001u, "watchdog enable");
	check_status("watchdog enable");
	echo_be16(0x0010, "watchdog value");
	check_status("watchdog value");
}

static uint16_t da_checksum(const unsigned char *buf, size_t len)
{
	uint16_t sum = 0;
	size_t i;

	for (i = 0; i + 1 < len; i += 2)
		sum ^= (uint16_t)(buf[i] | (buf[i + 1] << 8));
	if (len & 1)
		sum ^= buf[len - 1];
	return sum;
}

static void send_da(const unsigned char *da, size_t len)
{
	unsigned char want[2], got[2];
	size_t sent;

	log_msg("send DA (%zu bytes)", len);
	echo_u8(0xd7, "DA command");
	echo_be32(DA_ADDRESS, "DA address");
	echo_be32((uint32_t)len, "DA length");
	echo_be32(0, "DA reserved");
	check_status("DA header");
	for (sent = 0; sent < len; sent += 1024) {
		size_t chunk = len - sent < 1024 ? len - sent : 1024;

		if (write_all(tty_fd, da + sent, chunk) < 0)
			die("write DA");
	}
	put_be16(want, da_checksum(da, len));
	if (read_exact(tty_fd, got, 2, 5000) < 0) {
		log_msg("DA: no checksum");
		exit(1);
	}
	if (get_be16(got) != get_be16(want)) {
		log_msg("DA checksum mismatch: chip %04x local %04x",
			get_be16(got), get_be16(want));
		exit(1);
	}
	check_status("DA checksum");
}

static void jump_da(void)
{
	log_msg("jump to DA");
	echo_u8(0xd5, "jump command");
	echo_be32(DA_ADDRESS, "jump address");
	check_status("jump DA");
}

static void expect_u8(unsigned char want, const char *what, int timeout_ms)
{
	unsigned char got = 0;

	if (read_exact(tty_fd, &got, 1, timeout_ms) < 0) {
		log_msg("%s: no response (wanted %02x)", what, want);
		exit(1);
	}
	if (got != want) {
		log_msg("%s: expected %02x, got %02x", what, want, got);
		exit(1);
	}
}

static void sync_da(struct flash_info *info)
{
	unsigned char challenge[4];
	unsigned char report[18];

	log_msg("sync with DA");
	for (int i = 0; i < 4; i++) {
		if (read_exact(tty_fd, &challenge[i], 1, 3000) < 0) {
			log_msg("sync handshake: missing challenge byte %d", i + 1);
			exit(1);
		}
		send_u8((unsigned char)(challenge[i] ^ 0xff));
	}
	if (verbose_flag)
		log_msg("DA challenge %02x %02x %02x %02x", challenge[0],
			challenge[1], challenge[2], challenge[3]);
	expect_u8(0x5a, "sync handshake ack", 3000);
	send_u8(0x00);
	expect_u8(0x69, "sync acknowledge 1", 2000);
	expect_u8(0x69, "sync acknowledge 2", 2000);
	send_u8(0x5a);
	send_u8(0x00);
	expect_u8(0x69, "sync continue 1", 2000);
	send_u8(0x5a);
	expect_u8(0x69, "sync continue 2", 2000);
	send_u8(0x5a);
	/* The vendor DA switches its UART to 921600 bps at this point. */
	tcdrain(tty_fd);
	usleep(100000);
	set_tty_speed(tty_fd, B921600);
	usleep(200000);
	send_u8(0xc0);
	expect_u8(0xc0, "sync baud probe", 3000);
	send_u8(0x5a);
	expect_u8(0x5a, "sync report request", 3000);
	expect_u8(0x69, "sync report ready", 3000);
	send_u8(0x5a);
	if (read_exact(tty_fd, report, sizeof(report), 3000) < 0) {
		log_msg("sync: incomplete flash report");
		exit(1);
	}
	expect_u8(0x5a, "sync report terminator", 2000);
	info->manufacturer = get_be16(report);
	info->device1 = get_be16(report + 2);
	info->device2 = get_be16(report + 4);
	info->mount = get_be32(report + 6);
	info->base = get_be32(report + 10);
	info->size = get_be32(report + 14);
	log_msg("flash report: manufacturer=%04x device=%04x/%04x mount=%08x base=%08x size=%08x",
		info->manufacturer, info->device1, info->device2, info->mount,
		info->base, info->size);
	send_u8(0x5a);
}

static void format_flash(uint32_t begin, uint32_t length)
{
	unsigned char head[4], done = 0xff;
	int rounds = 0;

	log_msg("erase flash %08x length %u", begin, length);
	send_u8(0xd4);
	send_u8(0x00);
	send_be32(begin);
	send_be32(length);
	if (expect_bytes(tty_fd, "\x5a\x5a", 2, 5000, "erase start") < 0)
		exit(1);
	for (;;) {
		uint32_t header;
		if (read_exact(tty_fd, head, 4, 60000) < 0) {
			log_msg("erase: bad progress header");
			exit(1);
		}
		header = get_be32(head);
		if (read_exact(tty_fd, &done, 1, 60000) < 0) {
			log_msg("erase: no progress value");
			exit(1);
		}
		if (done >= 100 ? header != 0x00000000u : header != 0x00000bcdu) {
			log_msg("erase: bad progress header %08x at %u%%", header, done);
			exit(1);
		}
		if (verbose_flag)
			log_msg("erase progress %u%%", done);
		send_u8(0x5a);
		if (done >= 100)
			break;
		if (++rounds > 200) {
			log_msg("erase: progress stalled");
			exit(1);
		}
	}
	if (expect_bytes(tty_fd, "\x5a", 1, 5000, "erase done") < 0)
		exit(1);
}

static uint32_t packet_sum(const unsigned char *buf, size_t len)
{
	uint32_t sum = 0;

	for (size_t i = 0; i < len; i++)
		sum += buf[i];
	return sum;
}

static void send_image(uint32_t address, const unsigned char *data, size_t len,
		       bool bootloader)
{
	size_t total = (len + PACKET_SIZE - 1) / PACKET_SIZE * PACKET_SIZE;
	unsigned char *image = malloc(total);
	unsigned char *packet = malloc(PACKET_SIZE);
	uint32_t whole = 0;
	unsigned char want = 0x5a;

	if (!image || !packet)
		die("malloc");
	memset(image, 0xff, total);
	memcpy(image, data, len);
	log_msg("write image at %08x (%zu bytes, aligned %zu)", address, len, total);
	send_u8(0xb2);
	send_be32(address);
	send_be32((uint32_t)total);
	send_be32(PACKET_SIZE);
	if (expect_bytes(tty_fd, "\x5a\x5a", 2, 5000, "image start") < 0)
		exit(1);
	for (size_t off = 0; off < total; off += PACKET_SIZE) {
		unsigned char sum[4];
		uint32_t local;

		memcpy(packet, image + off, PACKET_SIZE);
		local = packet_sum(packet, PACKET_SIZE);
		whole += local;
		if (write_all(tty_fd, packet, PACKET_SIZE) < 0)
			die("write image packet");
		put_be32(sum, local);
		if (write_all(tty_fd, sum, 4) < 0)
			die("write image checksum");
		if (expect_bytes(tty_fd, "\x69", 1, 10000, "image packet ack") < 0)
			exit(1);
	}
	if (expect_bytes(tty_fd, &want, 1, 10000, "image end") < 0)
		exit(1);
	put_be32(packet, whole);
	if (write_all(tty_fd, packet, 4) < 0)
		die("write whole checksum");
	if (expect_bytes(tty_fd, &want, 1, 10000, "image whole checksum") < 0)
		exit(1);
	send_u8(bootloader ? 0x5a : 0xa5);
	if (expect_bytes(tty_fd, &want, 1, 10000, "image type confirm") < 0)
		exit(1);
	free(packet);
	free(image);
}

static void disconnect_da(unsigned int seconds)
{
	unsigned char want = 0x5a;

	log_msg("disconnect DA (reset in %u seconds)", seconds);
	send_u8(0xdb);
	send_u8(seconds >> 8);
	send_u8(seconds & 0xff);
	if (expect_bytes(tty_fd, &want, 1, 5000, "disconnect") < 0)
		exit(1);
}

static int download_mode(struct options *opts)
{
	unsigned char *da = NULL, *pt = NULL, *bt = NULL, *fw = NULL, *cfg = NULL;
	size_t da_len = 0, pt_len = 0, bt_len = 0, fw_len = 0, cfg_len = 0;
	struct flash_info info = { 0 };

	if (opts->mode == MODE_PROVISION && !opts->confirm_write) {
		log_msg("refusing to erase/write GNSS flash without --confirm-write");
		return 2;
	}
	da = load_file(opts->firmware_dir, "slave_da_UART.bin", &da_len);
	if (!da)
		return 1;
	if (opts->mode == MODE_PROVISION) {
		pt = load_file(opts->firmware_dir, "partition_table.bin", &pt_len);
		if (!pt)
			return 1;
		bt = load_file(opts->firmware_dir, "ag3335_bootloader.bin", &bt_len);
		if (!bt)
			return 1;
		if (!opts->bootloader_only) {
			fw = load_file(opts->firmware_dir, "gnss_demo.bin", &fw_len);
			if (!fw)
				return 1;
			cfg = load_file(opts->firmware_dir, "gnss_config.bin", &cfg_len);
			if (!cfg)
				return 1;
		}
	}
	if (opts->power) {
		power_fd = power_open(opts->power_dev);
		if (power_fd < 0)
			die("open power device");
	}
	power_cycle(opts);
	tty_fd = open_tty(opts->tty, 115200, opts->rtscts, false);
	if (tty_fd < 0)
		die("open tty");
	handshake();
	disable_wdt();
	send_da(da, da_len);
	jump_da();
	sync_da(&info);
	if (opts->mode == MODE_NO_WRITE) {
		log_msg("no-write probe complete; flash untouched");
		power_off_if_needed(opts);
		return 0;
	}
	if (opts->format) {
		if (info.base != FORMAT_BEGIN) {
			log_msg("flash base %08x does not match %08x",
				info.base, FORMAT_BEGIN);
			return 1;
		}
		format_flash(info.base, FORMAT_LENGTH);
	}
	send_image(PARTITION_TABLE_ADDRESS, pt, pt_len, false);
	send_image(BOOTLOADER_ADDRESS, bt, bt_len, true);
	if (!opts->bootloader_only) {
		send_image(FIRMWARE_ADDRESS, fw, fw_len, false);
		send_image(CONFIG_ADDRESS, cfg, cfg_len, false);
	}
	disconnect_da(5);
	log_msg("firmware write complete; receiver resetting, power left on");
	/* Keep power on so the chip can boot the newly written firmware. */
	opts->keep_power = true;
	if (tty_fd >= 0)
		close(tty_fd);
	tty_fd = -1;
	if (power_fd >= 0)
		close(power_fd);
	power_fd = -1;
	free(da);
	free(pt);
	free(bt);
	free(fw);
	free(cfg);
	return 0;
}

static int mkdir_parents(const char *path)
{
	char tmp[512];
	char *p;

	if (strlen(path) >= sizeof(tmp)) {
		log_msg("socket path too long");
		return -1;
	}
	strcpy(tmp, path);
	p = strrchr(tmp, '/');
	if (!p || p == tmp)
		return 0;
	*p = '\0';
	for (char *s = tmp + 1; *s; s++) {
		if (*s != '/')
			continue;
		*s = '\0';
		if (mkdir(tmp, 0755) < 0 && errno != EEXIST)
			return -1;
		*s = '/';
	}
	if (mkdir(tmp, 0755) < 0 && errno != EEXIST)
		return -1;
	return 0;
}

static int create_socket(const char *path)
{
	struct sockaddr_un addr;
	int fd;

	if (strlen(path) >= sizeof(addr.sun_path)) {
		log_msg("socket path too long: %s", path);
		return -1;
	}
	if (mkdir_parents(path) < 0) {
		log_msg("cannot create socket directory: %s", strerror(errno));
		return -1;
	}
	unlink(path);
	fd = socket(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
	if (fd < 0)
		return -1;
	memset(&addr, 0, sizeof(addr));
	addr.sun_family = AF_UNIX;
	strncpy(addr.sun_path, path, sizeof(addr.sun_path) - 1);
	if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
		log_msg("bind %s: %s", path, strerror(errno));
		close(fd);
		return -1;
	}
	if (chmod(path, 0666) < 0)
		log_msg("chmod socket: %s", strerror(errno));
	if (listen(fd, 8) < 0) {
		log_msg("listen: %s", strerror(errno));
		close(fd);
		unlink(path);
		return -1;
	}
	return fd;
}

static void close_client(struct client *c)
{
	if (c->fd >= 0) {
		close(c->fd);
		c->fd = -1;
	}
}

static void broadcast_line(struct daemon_state *d, const char *line, size_t len)
{
	char out[NMEA_MAX + 4];
	size_t out_len;
	int i;

	if (len + 2 > sizeof(out))
		return;
	memcpy(out, line, len);
	out[len] = '\r';
	out[len + 1] = '\n';
	out_len = len + 2;
	for (i = 0; i < MAX_CLIENTS; i++) {
		struct client *c = &d->clients[i];
		ssize_t w;

		if (c->fd < 0)
			continue;
		w = send(c->fd, out, out_len, MSG_NOSIGNAL);
		if (w < 0 && errno == EINTR) {
			w = send(c->fd, out, out_len, MSG_NOSIGNAL);
		}
		if (w != (ssize_t)out_len) {
			close_client(c);
			continue;
		}
	}
	d->forwarded++;
}

static bool gga_has_fix(const char *line, size_t len)
{
	char buf[NMEA_MAX];
	const char *p;
	int field = 0;

	if (len >= sizeof(buf))
		return false;
	memcpy(buf, line, len);
	buf[len] = '\0';
	if (strncmp(buf, "$GNGGA,", 7) != 0 && strncmp(buf, "$GPGGA,", 7) != 0 &&
	    strncmp(buf, "$GBGGA,", 7) != 0 && strncmp(buf, "$BDGGA,", 7) != 0)
		return false;
	p = buf;
	for (;;) {
		const char *comma = strchr(p, ',');
		size_t flen = comma ? (size_t)(comma - p) : strlen(p);

		if (field == 6)
			return flen > 0 && p[0] != '0';
		if (!comma)
			break;
		field++;
		p = comma + 1;
	}
	return false;
}

static void handle_sentence(struct daemon_state *d, const char *line, size_t len)
{
	if (!nmea_checksum_ok(line, len))
		return;
	if (len >= 6 && strncmp(line, "$PAIR", 5) == 0) {
		if (verbose_flag)
			log_msg("PAIR: %.*s", (int)len, line);
		return;
	}
	if (!is_nmea_sentence(line, len))
		return;
	d->sentences++;
	if (!d->first_sentence) {
		d->first_sentence = true;
		log_msg("NMEA stream started (%.5s)", line);
	}
	if (!d->first_fix && gga_has_fix(line, len)) {
		d->first_fix = true;
		log_msg("GNSS fix acquired: %.*s", (int)len, line);
	}
	broadcast_line(d, line, len);
}

static void process_tty_bytes(struct daemon_state *d, const unsigned char *buf,
			      size_t len)
{
	size_t i;

	for (i = 0; i < len; i++) {
		unsigned char c = buf[i];

		if (d->diag_len < sizeof(d->diag) - 1) {
			if (c == '\n' || c == '\r' || (c >= 0x20 && c < 0x7f))
				d->diag[d->diag_len++] = (c == '\r') ? '\n' : (char)c;
			else
				d->diag[d->diag_len++] = '.';
		}
		if (c == '$') {
			d->line_len = 0;
			d->in_sentence = true;
			d->line[d->line_len++] = '$';
			continue;
		}
		if (!d->in_sentence)
			continue;
		if (c == '\r' || c == '\n') {
			if (d->line_len > 0) {
				d->line[d->line_len] = '\0';
				handle_sentence(d, d->line, d->line_len);
			}
			d->line_len = 0;
			d->in_sentence = false;
			continue;
		}
		if (c < 0x20 || c >= 0x7f) {
			d->line_len = 0;
			d->in_sentence = false;
			continue;
		}
		if (d->line_len + 1 < sizeof(d->line))
			d->line[d->line_len++] = (char)c;
		else {
			d->line_len = 0;
			d->in_sentence = false;
		}
	}
}

static int daemon_cleanup(struct daemon_state *d, const struct options *opts)
{
	int i;

	for (i = 0; i < MAX_CLIENTS; i++)
		close_client(&d->clients[i]);
	if (d->listen_fd >= 0)
		close(d->listen_fd);
	unlink(opts->socket_path);
	if (d->tty_fd >= 0)
		close(d->tty_fd);
	if (power_fd >= 0) {
		if (opts->power && power_set(power_fd, false) < 0)
			log_msg("power off failed: %s", strerror(errno));
		close(power_fd);
	}
	return 0;
}

static bool wait_for_token(int fd, const char *token, double timeout)
{
	char buf[1024];
	size_t len = 0, tlen = strlen(token);
	double deadline = now_seconds() + timeout;

	while (now_seconds() < deadline) {
		struct pollfd pfd = { .fd = fd, .events = POLLIN };
		double left = deadline - now_seconds();
		int pr;
		ssize_t r;

		if (left <= 0)
			break;
		pr = poll(&pfd, 1, (int)(left * 1000) + 1);
		if (pr < 0) {
			if (errno == EINTR)
				continue;
			return false;
		}
		if (pr == 0)
			continue;
		r = read(fd, buf + len, sizeof(buf) - 1 - len);
		if (r < 0) {
			if (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK)
				continue;
			return false;
		}
		if (r == 0)
			continue;
		len += (size_t)r;
		buf[len] = '\0';
		if (memmem(buf, len, token, tlen))
			return true;
		if (len > sizeof(buf) - 2) {
			size_t keep = tlen + 64;

			if (keep > len)
				keep = len;
			memmove(buf, buf + len - keep, keep);
			len = keep;
		}
	}
	return false;
}

static int init_receiver(int fd)
{
	static const char wake[] = "$PAIR382,1*2E\r\n";
	static const char power_on[] = "$PAIR002*38\r\n";
	double deadline = now_seconds() + 2.5;
	bool acked = false;

	while (now_seconds() < deadline) {
		if (write_all(fd, wake, sizeof(wake) - 1) < 0)
			return -1;
		if (wait_for_token(fd, "$PAIR001,382,0", 0.08)) {
			acked = true;
			break;
		}
	}
	if (!acked) {
		log_msg("receiver did not acknowledge $PAIR382 wake");
		return -1;
	}
	if (write_all(fd, power_on, sizeof(power_on) - 1) < 0)
		return -1;
	if (!wait_for_token(fd, "$PAIR001,002,0", 5.0)) {
		log_msg("receiver did not acknowledge $PAIR002 power-on");
		return -1;
	}
	return 0;
}

static int wake_probe(int fd)
{
	static const char wake[] = "$PAIR382,1*2E\r\n";
	double deadline = now_seconds() + 2.5;

	while (now_seconds() < deadline) {
		if (write_all(fd, wake, sizeof(wake) - 1) < 0)
			return -1;
		if (wait_for_token(fd, "$PAIR001,382,0", 0.08))
			return 0;
	}
	return -1;
}

static int brom_probe(int fd)
{
	unsigned char b;
	double deadline = now_seconds() + 2.5;

	while (now_seconds() < deadline) {
		b = 0xa0;
		if (write_all(fd, &b, 1) < 0)
			return -1;
		if (read_exact(fd, &b, 1, 100) == 0 && b == 0x5f)
			return 0;
	}
	return -1;
}

static int ensure_firmware_mode(struct options *opts)
{
	struct options auto_opts;
	int rc;

	if (opts->power) {
		power_fd = power_open(opts->power_dev);
		if (power_fd < 0) {
			log_msg("open %s: %s", opts->power_dev, strerror(errno));
			return 1;
		}
	}
	power_cycle(opts);
	tty_fd = open_tty(opts->tty, opts->baud, opts->rtscts, true);
	if (tty_fd < 0) {
		log_msg("open %s at %d: %s", opts->tty, opts->baud, strerror(errno));
		if (power_fd >= 0) {
			if (opts->power)
				(void)power_set(power_fd, false);
			close(power_fd);
			power_fd = -1;
		}
		return 1;
	}
	if (wake_probe(tty_fd) == 0) {
		log_msg("GNSS firmware already running; no flash write needed");
		close(tty_fd);
		tty_fd = -1;
		if (power_fd >= 0) {
			if (opts->power && power_set(power_fd, false) < 0)
				log_msg("power off failed: %s", strerror(errno));
			close(power_fd);
			power_fd = -1;
		}
		return 0;
	}
	close(tty_fd);
	tty_fd = -1;
	/* No 921600 wake ack: reset once and check whether the chip is sitting
	 * in BROM at 115200. Only a confirmed BROM response permits a write. */
	if (power_fd >= 0) {
		if (opts->power) {
			if (power_set(power_fd, false) < 0) {
				log_msg("power off failed: %s", strerror(errno));
				close(power_fd);
				power_fd = -1;
				return 1;
			}
			usleep(100000);
			if (power_set(power_fd, true) < 0) {
				log_msg("power on failed: %s", strerror(errno));
				close(power_fd);
				power_fd = -1;
				return 1;
			}
		}
	}
	tty_fd = open_tty(opts->tty, 115200, opts->rtscts, true);
	if (tty_fd < 0) {
		log_msg("open %s at 115200: %s", opts->tty, strerror(errno));
		if (power_fd >= 0) {
			if (opts->power)
				(void)power_set(power_fd, false);
			close(power_fd);
			power_fd = -1;
		}
		return 1;
	}
	if (brom_probe(tty_fd) != 0) {
		log_msg("GNSS did not answer at 921600 or BROM 115200; leaving flash untouched");
		close(tty_fd);
		tty_fd = -1;
		if (power_fd >= 0) {
			if (opts->power)
				(void)power_set(power_fd, false);
			close(power_fd);
			power_fd = -1;
		}
		return 1;
	}
	close(tty_fd);
	tty_fd = -1;
	if (power_fd >= 0) {
		if (opts->power)
			(void)power_set(power_fd, false);
		close(power_fd);
		power_fd = -1;
	}
	log_msg("GNSS is in BROM; automatically provisioning firmware from %s",
		opts->firmware_dir);
	auto_opts = *opts;
	auto_opts.mode = MODE_PROVISION;
	auto_opts.confirm_write = true;
	auto_opts.format = true;
	auto_opts.bootloader_only = false;
	rc = download_mode(&auto_opts);
	if (rc == 0)
		log_msg("automatic GNSS firmware provisioning complete");
	return rc;
}

static int count_clients(const struct daemon_state *d)
{
	int n = 0;

	for (int i = 0; i < MAX_CLIENTS; i++) {
		if (d->clients[i].fd >= 0)
			n++;
	}
	return n;
}

static void deactivate_receiver(struct daemon_state *d, const struct options *opts)
{
	if (d->tty_fd >= 0) {
		close(d->tty_fd);
		d->tty_fd = -1;
	}
	if (power_fd >= 0) {
		if (opts->power && power_set(power_fd, false) < 0)
			log_msg("power off failed: %s", strerror(errno));
		close(power_fd);
		power_fd = -1;
	}
	d->first_sentence = false;
	d->line_len = 0;
	d->in_sentence = false;
	d->diag_len = 0;
}

static int activate_receiver(struct daemon_state *d, const struct options *opts)
{
	if (opts->power && power_fd < 0) {
		power_fd = power_open(opts->power_dev);
		if (power_fd < 0) {
			log_msg("open %s: %s", opts->power_dev, strerror(errno));
			return -1;
		}
	}
	power_cycle(opts);
	d->tty_fd = open_tty(opts->tty, opts->baud, opts->rtscts, true);
	if (d->tty_fd < 0) {
		log_msg("open %s at %d: %s", opts->tty, opts->baud, strerror(errno));
		deactivate_receiver(d, opts);
		return -1;
	}
	d->first_sentence = false;
	d->line_len = 0;
	d->in_sentence = false;
	d->diag_len = 0;
	if (init_receiver(d->tty_fd) < 0) {
		log_msg("run 'elish-airoha-gnss --probe' or '--no-write' to diagnose the receiver");
		deactivate_receiver(d, opts);
		return -1;
	}
	return 0;
}

static int daemon_mode(struct options *opts)
{
	struct daemon_state d;
	int ret = 1;
	double wait_deadline = 0;
	double idle_since = 0;

	memset(&d, 0, sizeof(d));
	d.tty_fd = -1;
	d.listen_fd = -1;
	d.start.tv_sec = 0;
	for (int i = 0; i < MAX_CLIENTS; i++)
		d.clients[i].fd = -1;
	clock_gettime(CLOCK_MONOTONIC, &d.start);

	signal(SIGTERM, signal_handler);
	signal(SIGINT, signal_handler);
	signal(SIGPIPE, SIG_IGN);

	if (opts->idle_timeout <= 0) {
		if (activate_receiver(&d, opts) < 0)
			goto out;
		/* Publish the socket only after receiver initialization so a present
		 * socket implies the NMEA loop is ready to serve. */
		d.listen_fd = create_socket(opts->socket_path);
		if (d.listen_fd < 0)
			goto out;
		log_msg("serving NMEA on %s (tty %s, %d baud)", opts->socket_path,
			opts->tty, opts->baud);
		wait_deadline = now_seconds() + opts->wait_seconds;
	} else {
		d.listen_fd = create_socket(opts->socket_path);
		if (d.listen_fd < 0)
			goto out;
		log_msg("serving NMEA on-demand on %s (idle timeout %d s)",
			opts->socket_path, opts->idle_timeout);
	}

	while (!stop_requested) {
		struct pollfd fds[2 + MAX_CLIENTS];
		int map[2 + MAX_CLIENTS];
		int nfds = 0;
		int tty_idx = -1;
		int client_start;
		int timeout_ms;
		int pr;

		fds[nfds].fd = d.listen_fd;
		fds[nfds].events = POLLIN;
		fds[nfds].revents = 0;
		nfds++;
		if (d.tty_fd >= 0) {
			tty_idx = nfds;
			fds[nfds].fd = d.tty_fd;
			fds[nfds].events = POLLIN;
			fds[nfds].revents = 0;
			nfds++;
		}
		client_start = nfds;
		for (int i = 0; i < MAX_CLIENTS; i++) {
			if (d.clients[i].fd < 0)
				continue;
			fds[nfds].fd = d.clients[i].fd;
			fds[nfds].events = POLLIN | POLLHUP | POLLERR;
			fds[nfds].revents = 0;
			map[nfds] = i;
			nfds++;
		}
		timeout_ms = (d.tty_fd < 0) ? -1 : 1000;
		pr = poll(fds, (nfds_t)nfds, timeout_ms);
		if (pr < 0) {
			if (errno == EINTR)
				continue;
			log_msg("poll: %s", strerror(errno));
			break;
		}
		if (tty_idx >= 0) {
			if (fds[tty_idx].revents & POLLIN) {
				unsigned char buf[1024];

				for (;;) {
					ssize_t r = read(d.tty_fd, buf, sizeof(buf));

					if (r > 0) {
						if (opts->verbose) {
							fprintf(stderr, "rx:");
							for (ssize_t i = 0; i < r; i++)
								fprintf(stderr, " %02x", buf[i]);
							fprintf(stderr, "\n");
						}
						process_tty_bytes(&d, buf, (size_t)r);
						continue;
					}
					if (r < 0 && (errno == EAGAIN || errno == EWOULDBLOCK))
						break;
					if (r < 0 && errno == EINTR)
						continue;
					if (r == 0)
						break;
					log_msg("tty read: %s", strerror(errno));
					if (opts->idle_timeout > 0) {
						for (int i = 0; i < MAX_CLIENTS; i++)
							close_client(&d.clients[i]);
						deactivate_receiver(&d, opts);
						idle_since = 0;
						break;
					}
					goto out;
				}
			} else if (fds[tty_idx].revents & (POLLERR | POLLHUP | POLLNVAL)) {
				log_msg("tty %s disconnected", opts->tty);
				if (opts->idle_timeout > 0) {
					for (int i = 0; i < MAX_CLIENTS; i++)
						close_client(&d.clients[i]);
					deactivate_receiver(&d, opts);
					idle_since = 0;
				} else {
					goto out;
				}
			}
		}
		if (fds[0].revents & POLLIN) {
			for (;;) {
				int cfd = accept4(d.listen_fd, NULL, NULL,
						  SOCK_NONBLOCK | SOCK_CLOEXEC);
				int slot = -1;

				if (cfd < 0) {
					if (errno == EAGAIN || errno == EWOULDBLOCK)
						break;
					if (errno == EINTR)
						continue;
					log_msg("accept: %s", strerror(errno));
					break;
				}
				for (int i = 0; i < MAX_CLIENTS; i++) {
					if (d.clients[i].fd < 0) {
						slot = i;
						break;
					}
				}
				if (slot < 0) {
					close(cfd);
					continue;
				}
				d.clients[slot].fd = cfd;
				idle_since = 0;
				log_msg("client connected");
				if (d.tty_fd < 0) {
					log_msg("activating GNSS receiver for client");
					if (activate_receiver(&d, opts) < 0) {
						log_msg("failed to activate GNSS receiver; closing client");
						close_client(&d.clients[slot]);
						continue;
					}
					wait_deadline = now_seconds() + opts->wait_seconds;
				}
			}
		}
		for (int j = client_start; j < nfds; j++) {
			int ci = map[j];

			if (d.clients[ci].fd < 0)
				continue;
			if (fds[j].revents & (POLLERR | POLLHUP | POLLNVAL)) {
				close_client(&d.clients[ci]);
				continue;
			}
			if (fds[j].revents & POLLIN) {
				char discard[64];
				ssize_t r = recv(d.clients[ci].fd, discard,
						 sizeof(discard), 0);

				if (r == 0 || (r < 0 && errno != EAGAIN &&
					       errno != EWOULDBLOCK))
					close_client(&d.clients[ci]);
			}
		}
		if (d.tty_fd >= 0 && !d.first_sentence && now_seconds() > wait_deadline) {
			d.diag[d.diag_len] = '\0';
			log_msg("no NMEA received within %d s on %s; tty preview: %s",
				opts->wait_seconds, opts->tty,
				d.diag_len ? d.diag : "(no bytes)");
			log_msg("run 'elish-airoha-gnss --probe' or '--no-write' to diagnose the receiver");
			if (opts->idle_timeout > 0) {
				for (int i = 0; i < MAX_CLIENTS; i++)
					close_client(&d.clients[i]);
				deactivate_receiver(&d, opts);
				idle_since = 0;
				continue;
			}
			goto out;
		}
		if (opts->idle_timeout > 0 && d.tty_fd >= 0) {
			if (count_clients(&d) == 0) {
				if (idle_since == 0) {
					idle_since = now_seconds();
				} else if (now_seconds() - idle_since >= opts->idle_timeout) {
					log_msg("no clients for %d s; powering off GNSS receiver",
						opts->idle_timeout);
					deactivate_receiver(&d, opts);
					idle_since = 0;
				}
			} else {
				idle_since = 0;
			}
		}
	}
	ret = 0;
out:
	daemon_cleanup(&d, opts);
	return ret;
}

static void usage(const char *prog)
{
	fprintf(stderr,
		"Usage: %s [mode] [options]\n"
		"\n"
		"Modes (default: --daemon):\n"
		"  --daemon            power the GNSS, read NMEA and serve a Unix socket\n"
		"  --probe             probe baud rates for NMEA without writing flash\n"
		"  --no-write          BROM/DA handshake and flash report only (no write)\n"
		"  --provision         write AG3335 firmware files (requires --confirm-write)\n"
		"  --ensure-firmware   probe receiver and auto-provision from BROM if blank\n"
		"  --power-on          power the GNSS receiver on and exit\n"
		"  --power-off         power the GNSS receiver off and exit\n"
		"\n"
		"Options:\n"
		"  --tty PATH          serial device (default %s)\n"
		"  --power-dev PATH    power control node (default %s)\n"
		"  --socket PATH       NMEA Unix socket (default %s)\n"
		"  --firmware-dir DIR  AG3335 firmware directory (default %s)\n"
		"  --baud N            daemon baud rate (default 921600)\n"
		"  --bauds LIST        probe baud list (default 921600,115200,230400,9600)\n"
		"  --seconds N         seconds per baud in probe mode (default 3)\n"
		"  --settle N          seconds after power-on in probe mode (default 1)\n"
		"  --wait N            daemon NMEA wait timeout seconds (default 15)\n"
		"  --idle-timeout N    on-demand mode: power off after N s with 0 clients (0=always-on)\n"
		"  --wake 0|1          drive the host wakeup line after power-on\n"
		"  --no-power          do not touch the power control node\n"
		"  --keep-power        leave GNSS powered on exit\n"
		"  --rtscts            enable hardware flow control\n"
		"  --format            erase the GNSS flash before --provision write\n"
		"  --bootloader-only   only write partition_table and bootloader\n"
		"  --confirm-write     required together with --provision\n"
		"  --verbose           log raw bytes and diagnostics\n"
		"  -h, --help          show this help\n",
		prog, DEFAULT_TTY, DEFAULT_POWER_DEV, DEFAULT_SOCKET,
		DEFAULT_FIRMWARE_DIR);
}

static const char *arg_value(int argc, char **argv, int *i, const char *opt)
{
	if (*i + 1 >= argc) {
		log_msg("%s requires a value", opt);
		exit(2);
	}
	return argv[++(*i)];
}

int main(int argc, char **argv)
{
	struct options opts = {
		.mode = MODE_NONE,
		.tty = DEFAULT_TTY,
		.power_dev = DEFAULT_POWER_DEV,
		.socket_path = DEFAULT_SOCKET,
		.firmware_dir = DEFAULT_FIRMWARE_DIR,
		.bauds = "921600,115200,230400,9600",
		.baud = DEFAULT_BAUD,
		.seconds = 3,
		.settle = 1,
		.wait_seconds = 15,
		.idle_timeout = 0,
		.wake = -1,
		.power = true,
		.keep_power = false,
		.rtscts = false,
	};

	for (int i = 1; i < argc; i++) {
		const char *a = argv[i];

		if (!strcmp(a, "-h") || !strcmp(a, "--help")) {
			usage(argv[0]);
			return 0;
		} else if (!strcmp(a, "--daemon")) {
			opts.mode = MODE_DAEMON;
		} else if (!strcmp(a, "--probe")) {
			opts.mode = MODE_PROBE;
		} else if (!strcmp(a, "--no-write")) {
			opts.mode = MODE_NO_WRITE;
		} else if (!strcmp(a, "--provision")) {
			opts.mode = MODE_PROVISION;
		} else if (!strcmp(a, "--ensure-firmware")) {
			opts.mode = MODE_ENSURE_FIRMWARE;
		} else if (!strcmp(a, "--power-on")) {
			opts.mode = MODE_POWER_ON;
		} else if (!strcmp(a, "--power-off")) {
			opts.mode = MODE_POWER_OFF;
		} else if (!strcmp(a, "--tty")) {
			opts.tty = arg_value(argc, argv, &i, a);
		} else if (!strcmp(a, "--power-dev")) {
			opts.power_dev = arg_value(argc, argv, &i, a);
		} else if (!strcmp(a, "--socket")) {
			opts.socket_path = arg_value(argc, argv, &i, a);
		} else if (!strcmp(a, "--firmware-dir")) {
			opts.firmware_dir = arg_value(argc, argv, &i, a);
		} else if (!strcmp(a, "--baud")) {
			opts.baud = atoi(arg_value(argc, argv, &i, a));
		} else if (!strcmp(a, "--bauds")) {
			opts.bauds = arg_value(argc, argv, &i, a);
		} else if (!strcmp(a, "--seconds")) {
			opts.seconds = atoi(arg_value(argc, argv, &i, a));
		} else if (!strcmp(a, "--settle")) {
			opts.settle = atoi(arg_value(argc, argv, &i, a));
		} else if (!strcmp(a, "--wait")) {
			opts.wait_seconds = atoi(arg_value(argc, argv, &i, a));
		} else if (!strcmp(a, "--idle-timeout")) {
			opts.idle_timeout = atoi(arg_value(argc, argv, &i, a));
			if (opts.idle_timeout < 0) {
				log_msg("--idle-timeout must be >= 0");
				return 2;
			}
		} else if (!strcmp(a, "--wake")) {
			opts.wake = atoi(arg_value(argc, argv, &i, a));
		} else if (!strcmp(a, "--no-power")) {
			opts.power = false;
		} else if (!strcmp(a, "--keep-power")) {
			opts.keep_power = true;
		} else if (!strcmp(a, "--rtscts")) {
			opts.rtscts = true;
		} else if (!strcmp(a, "--format")) {
			opts.format = true;
		} else if (!strcmp(a, "--bootloader-only")) {
			opts.bootloader_only = true;
		} else if (!strcmp(a, "--confirm-write")) {
			opts.confirm_write = true;
		} else if (!strcmp(a, "--verbose")) {
			opts.verbose = true;
		} else {
			log_msg("unknown option: %s", a);
			usage(argv[0]);
			return 2;
		}
	}
	verbose_flag = opts.verbose;
	if (opts.mode == MODE_NONE)
		opts.mode = MODE_DAEMON;

	switch (opts.mode) {
	case MODE_PROBE:
		return probe_mode(&opts);
	case MODE_NO_WRITE:
	case MODE_PROVISION:
		return download_mode(&opts);
	case MODE_ENSURE_FIRMWARE:
		return ensure_firmware_mode(&opts);
	case MODE_POWER_ON:
	case MODE_POWER_OFF:
		power_fd = power_open(opts.power_dev);
		if (power_fd < 0)
			die("open power device");
		if (power_set(power_fd, opts.mode == MODE_POWER_ON) < 0)
			die("power control");
		close(power_fd);
		return 0;
	case MODE_DAEMON:
	case MODE_NONE:
		return daemon_mode(&opts);
	}
	return 2;
}
