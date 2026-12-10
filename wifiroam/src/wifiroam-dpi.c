// SPDX-License-Identifier: GPL-2.0-or-later
/*
 * wifiroam-dpi - lightweight DPI daemon for wifiroam app control.
 *
 * Receives the first packet of each flow via NFQUEUE (queue number 0),
 * extracts the TLS SNI (from TCP ClientHello) or QUIC SNI (from QUIC
 * Initial), and drops the flow if the SNI matches a blocked domain for
 * the source device. Subsequent packets of the same flow are decided
 * from a userspace flow cache (no re-parsing).
 *
 * Blocklist is read from /tmp/wifiroam/dpi_blocklist, written by
 * wifiroamd. Format (one line per device IP):
 *   <mac> <ip> <domain1>,<domain2>,...
 * Reload on SIGHUP.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <ctype.h>
#include <fcntl.h>
#include <unistd.h>
#include <signal.h>
#include <errno.h>
#include <time.h>
#include <sys/stat.h>
#include <syslog.h>
#include <poll.h>
#include <arpa/inet.h>
#include <libnetfilter_queue/libnetfilter_queue.h>
#include <libmnl/libmnl.h>
#include <linux/netfilter.h>
#include <linux/ip.h>
#include <linux/ipv6.h>
#include <linux/tcp.h>
#include <linux/udp.h>

#define DPI_QUEUE_NUM   0
#define BLOCKLIST_PATH  "/tmp/wifiroam/dpi_blocklist"
#define BLOCK_APPS_PATH "/tmp/wifiroam/dpi_block_apps"
#define SIGNATURES_PATH "/tmp/wifiroam/dpi_signatures"
#define RECOG_PATH      "/tmp/wifiroam/dpi_recognized"
#define FLOW_CACHE_MAX  4096
#define FLOW_TTL        120     /* seconds */
#define NEIGH_REFRESH   10      /* neighbor cache refresh interval (s) */
#define BL_CHECK_INTERVAL 15    /* blocklist mtime poll interval (s) */
#define SIG_MAX_POS     16      /* max byte-position checks per dict rule */

/* ---- OpenAppFilter-style signatures from feature.cfg ----
 * U <host-pattern> <appid>   substring match on TLS SNI / HTTP Host
 * R <path-pattern> <appid>   substring match on HTTP request path
 * D <appid> <proto> <sport> <dport> <pos:hex|...> <search>
 *   byte-position signature: payload[pos] must equal hex value;
 *   negative pos counts from the end of the payload.
 */
typedef struct {
	int pos;
	unsigned char val;
} sig_pos_t;

typedef struct {
	int appid;
	int proto;              /* 0 any, IPPROTO_TCP, IPPROTO_UDP */
	int sport;              /* 0 any */
	char dport[48];
	char search[64];
	int npos;
	sig_pos_t pos[SIG_MAX_POS];
} sig_rule_t;

typedef struct {
	int appid;
	char pattern[192];
} sig_text_t;

static sig_text_t *g_urls = NULL;
static int g_url_n = 0;
static sig_text_t *g_reqs = NULL;
static int g_req_n = 0;
static sig_rule_t *g_rules = NULL;
static int g_rule_n = 0;
static time_t g_sig_mtime = 0;

typedef struct {
	char mac[18];
	int *appids;
	int n;
} bapp_t;

static bapp_t *g_bapps = NULL;
static int g_bapps_n = 0;
static time_t g_bapps_mtime = 0;

/* ---- blocklist: mac -> { domains[] } ---- */
typedef struct {
	char   mac[18];
	char **domains;
	int    ndom;
} blent_t;

static blent_t *g_bl = NULL;
static int      g_bl_n = 0;
static time_t   g_bl_mtime = 0;    /* last loaded blocklist mtime */

/* ---- neighbor cache: ip -> mac ---- */
typedef struct {
	char ip[46];
	char mac[18];
} neit_t;
static neit_t  *g_neigh = NULL;
static int      g_neigh_n = 0;
static time_t   g_neigh_ts = 0;

static volatile sig_atomic_t g_reload = 0;
static volatile sig_atomic_t g_stop = 0;

static void bl_free(void)
{
	int i, j;
	for (i = 0; i < g_bl_n; i++) {
		for (j = 0; j < g_bl[i].ndom; j++)
			free(g_bl[i].domains[j]);
		free(g_bl[i].domains);
	}
	free(g_bl);
	g_bl = NULL;
	g_bl_n = 0;
}

/* Load blocklist from disk: lines of "<mac> <dom1>,<dom2>,..." */
static void bl_load(void)
{
	struct stat st;
	if (stat(BLOCKLIST_PATH, &st) != 0) { bl_free(); g_bl_mtime = 0; return; }
	FILE *f = fopen(BLOCKLIST_PATH, "r");
	if (!f) { bl_free(); g_bl_mtime = 0; return; }
	g_bl_mtime = st.st_mtime;

	char line[1024];
	int cap = 16, n = 0;
	blent_t *arr = calloc(cap, sizeof(*arr));
	if (!arr) { fclose(f); return; }

	while (fgets(line, sizeof(line), f)) {
		char *p = line;
		while (*p == ' ' || *p == '\t') p++;
		if (*p == '#' || *p == '\n' || *p == '\0') continue;

		char *mac = strsep(&p, " \t");
		if (!mac || !p) continue;
		while (*p == ' ' || *p == '\t') p++;
		char *doms = p;
		size_t dl = strlen(doms);
		while (dl > 0 && (doms[dl-1] == '\n' || doms[dl-1] == '\r'))
			doms[--dl] = '\0';

		if (n >= cap) {
			cap *= 2;
			arr = realloc(arr, cap * sizeof(*arr));
			if (!arr) break;
		}
		blent_t *e = &arr[n];
		snprintf(e->mac, sizeof(e->mac), "%s", mac);
		e->domains = NULL;
		e->ndom = 0;

		char *save = NULL;
		char *tok = strtok_r(doms, ",", &save);
		while (tok) {
			char *d = strdup(tok);
			if (d) {
				e->domains = realloc(e->domains,
					(e->ndom + 1) * sizeof(char *));
				if (e->domains) e->domains[e->ndom++] = d;
				else free(d);
			}
			tok = strtok_r(NULL, ",", &save);
		}
		if (e->ndom > 0) n++;
	}
	fclose(f);
	bl_free();
	g_bl = arr;
	g_bl_n = n;
}

/* Return 1 if the blocklist file's mtime differs from the last loaded
 * version.  Used as a safety net so the daemon picks up changes even if
 * the controlling process forgets to send SIGHUP. */
static int bl_mtime_changed(void)
{
	struct stat st;
	if (stat(BLOCKLIST_PATH, &st) != 0)
		return g_bl_mtime != 0;
	return st.st_mtime != g_bl_mtime;
}

/* Find blocklist entry by MAC (case-insensitive: blocklist may be
 * upper-case while /proc/net/arp is lower-case). */
static blent_t *bl_find_mac(const char *mac)
{
	int i;
	for (i = 0; i < g_bl_n; i++)
		if (strcasecmp(g_bl[i].mac, mac) == 0)
			return &g_bl[i];
	return NULL;
}

/* ---------------- signatures (OpenAppFilter style) ---------------- */

static int sig_text_cmp(const void *a, const void *b)
{
	const sig_text_t *x = a, *y = b;
	size_t lx = strlen(x->pattern), ly = strlen(y->pattern);
	if (lx != ly)
		return lx < ly ? 1 : -1;      /* longer patterns first */
	return strcmp(x->pattern, y->pattern);
}

static void sig_free(void)
{
	free(g_urls); g_urls = NULL; g_url_n = 0;
	free(g_reqs); g_reqs = NULL; g_req_n = 0;
	free(g_rules); g_rules = NULL; g_rule_n = 0;
}

static void sig_add_text(sig_text_t **arr, int *n, const char *pat, int appid)
{
	if (!pat || !*pat || appid <= 0) return;
	sig_text_t *tmp = realloc(*arr, (*n + 1) * sizeof(**arr));
	if (!tmp) return;
	*arr = tmp;
	sig_text_t *e = &tmp[(*n)++];
	memset(e, 0, sizeof(*e));
	e->appid = appid;
	snprintf(e->pattern, sizeof(e->pattern), "%s", pat);
}

static int proto_num(const char *s)
{
	if (!s) return 0;
	if (!strcmp(s, "tcp")) return IPPROTO_TCP;
	if (!strcmp(s, "udp")) return IPPROTO_UDP;
	return 0;
}

static void sig_load(void)
{
	struct stat st;
	if (stat(SIGNATURES_PATH, &st) != 0) { sig_free(); g_sig_mtime = 0; return; }
	FILE *f = fopen(SIGNATURES_PATH, "r");
	if (!f) { sig_free(); g_sig_mtime = 0; return; }
	g_sig_mtime = st.st_mtime;
	sig_free();

	char line[512];
	while (fgets(line, sizeof(line), f)) {
		char *p = line;
		while (*p == ' ' || *p == '\t') p++;
		size_t l = strlen(p);
		while (l && (p[l-1] == '\n' || p[l-1] == '\r')) p[--l] = 0;
		if (!*p) continue;
		char type = p[0];
		char *rest = p + 1;
		if (*rest == '\t') rest++;
		char *f1 = strsep(&rest, "\t");
		char *f2 = rest ? strsep(&rest, "\t") : NULL;
		if (!f1) continue;
		if (type == 'U' || type == 'R') {
			int appid = f2 ? atoi(f2) : 0;
			if (type == 'U') sig_add_text(&g_urls, &g_url_n, f1, appid);
			else sig_add_text(&g_reqs, &g_req_n, f1, appid);
		} else if (type == 'D') {
			int appid = atoi(f1);
			char *proto = f2;
			char *sport = rest ? strsep(&rest, "\t") : NULL;
			char *dport = rest ? strsep(&rest, "\t") : NULL;
			char *dict = rest ? strsep(&rest, "\t") : NULL;
			char *search = rest ? strsep(&rest, "\t") : NULL;
			if (appid <= 0 || !proto || !dict) continue;
			sig_rule_t *tmp = realloc(g_rules, (g_rule_n + 1) * sizeof(*g_rules));
			if (!tmp) break;
			g_rules = tmp;
			sig_rule_t *r = &g_rules[g_rule_n];
			memset(r, 0, sizeof(*r));
			r->appid = appid;
			r->proto = proto_num(proto);
			r->sport = sport ? atoi(sport) : 0;
			if (dport) snprintf(r->dport, sizeof(r->dport), "%s", dport);
			if (search) snprintf(r->search, sizeof(r->search), "%s", search);
			char *save = NULL;
			char *tok = strtok_r(dict, "|", &save);
			while (tok && r->npos < SIG_MAX_POS) {
				int idx; unsigned val;
				if (sscanf(tok, "%d:%x", &idx, &val) == 2) {
					r->pos[r->npos].pos = idx;
					r->pos[r->npos].val = (unsigned char)val;
					r->npos++;
				}
				tok = strtok_r(NULL, "|", &save);
			}
			if (r->npos > 0) g_rule_n++;
		}
	}
	fclose(f);
	if (g_url_n > 1) qsort(g_urls, g_url_n, sizeof(*g_urls), sig_text_cmp);
	if (g_req_n > 1) qsort(g_reqs, g_req_n, sizeof(*g_reqs), sig_text_cmp);
	syslog(LOG_INFO, "DPI signatures: %d urls, %d reqs, %d dict rules",
	       g_url_n, g_req_n, g_rule_n);
}

static void bapps_free(void)
{
	int i;
	for (i = 0; i < g_bapps_n; i++) free(g_bapps[i].appids);
	free(g_bapps); g_bapps = NULL; g_bapps_n = 0;
}

static void bapps_load(void)
{
	struct stat st;
	if (stat(BLOCK_APPS_PATH, &st) != 0) { bapps_free(); g_bapps_mtime = 0; return; }
	FILE *f = fopen(BLOCK_APPS_PATH, "r");
	if (!f) { bapps_free(); g_bapps_mtime = 0; return; }
	g_bapps_mtime = st.st_mtime;
	bapps_free();

	char line[1024];
	while (fgets(line, sizeof(line), f)) {
		char *p = line;
		while (*p == ' ' || *p == '\t') p++;
		char *sp = strchr(p, ' ');
		if (!sp) continue;
		*sp = 0;
		char *ids = sp + 1;
		size_t dl = strlen(ids);
		while (dl && (ids[dl-1] == '\n' || ids[dl-1] == '\r')) ids[--dl] = 0;
		bapp_t *tmp = realloc(g_bapps, (g_bapps_n + 1) * sizeof(*g_bapps));
		if (!tmp) break;
		g_bapps = tmp;
		bapp_t *e = &g_bapps[g_bapps_n];
		memset(e, 0, sizeof(*e));
		snprintf(e->mac, sizeof(e->mac), "%.17s", p);
		char *save = NULL;
		char *tok = strtok_r(ids, ",", &save);
		while (tok) {
			int id = atoi(tok);
			if (id > 0) {
				int *ap = realloc(e->appids, (e->n + 1) * sizeof(int));
				if (ap) { e->appids = ap; e->appids[e->n++] = id; }
			}
			tok = strtok_r(NULL, ",", &save);
		}
		if (e->n) g_bapps_n++;
	}
	fclose(f);
	syslog(LOG_INFO, "DPI block apps: %d entries", g_bapps_n);
}

static int sig_mtime_changed(void)
{
	struct stat st;
	if (stat(SIGNATURES_PATH, &st) != 0) return g_sig_mtime != 0;
	return st.st_mtime != g_sig_mtime;
}

static int bapps_mtime_changed(void)
{
	struct stat st;
	if (stat(BLOCK_APPS_PATH, &st) != 0) return g_bapps_mtime != 0;
	return st.st_mtime != g_bapps_mtime;
}

static const char *ci_strstr(const char *hay, const char *needle)
{
	if (!hay || !needle || !*needle) return NULL;
	size_t nl = strlen(needle);
	for (const char *p = hay; *p; p++) {
		size_t i = 0;
		while (i < nl && p[i] &&
		       tolower((unsigned char)p[i]) == tolower((unsigned char)needle[i]))
			i++;
		if (i == nl) return p;
	}
	return NULL;
}

static int sig_text_match(sig_text_t *arr, int n, const char *text)
{
	int i;
	if (!text || !*text) return 0;
	for (i = 0; i < n; i++)
		if (ci_strstr(text, arr[i].pattern))
			return arr[i].appid;
	return 0;
}

static int mem_has(const unsigned char *d, int len, const char *needle)
{
	size_t nl = strlen(needle);
	int i;
	if (!nl || (int)nl > len) return 0;
	for (i = 0; i + (int)nl <= len; i++)
		if (memcmp(d + i, needle, nl) == 0) return 1;
	return 0;
}

/* dport spec: "443", "1000-2000", "!443", multiple separated by | */
static int port_range_match(const char *spec, int port)
{
	char buf[64];
	int has_not = 0;
	char *save = NULL, *tok;

	if (!spec || !*spec) return 1;
	snprintf(buf, sizeof(buf), "%s", spec);
	for (tok = strtok_r(buf, "|", &save); tok; tok = strtok_r(NULL, "|", &save))
		if (*tok == '!') { has_not = 1; break; }

	snprintf(buf, sizeof(buf), "%s", spec);
	save = NULL;
	for (tok = strtok_r(buf, "|", &save); tok; tok = strtok_r(NULL, "|", &save)) {
		while (*tok == ' ') tok++;
		int neg = 0;
		if (*tok == '!') { neg = 1; tok++; }
		while (*tok == ' ') tok++;
		int start = 0, end = 0;
		if (sscanf(tok, "%d-%d", &start, &end) != 2) {
			if (sscanf(tok, "%d", &start) != 1) continue;
			end = start;
		}
		int hit = (port >= start && port <= end);
		if (has_not) {
			if (neg && hit) return 0;
		} else if (hit) {
			return 1;
		}
	}
	return has_not ? 1 : 0;
}

static int sig_dict_match(const unsigned char *d, int len, int proto, int sport, int dport)
{
	int i, j;
	for (i = 0; i < g_rule_n; i++) {
		sig_rule_t *r = &g_rules[i];
		if (r->proto && r->proto != proto) continue;
		if (r->sport && r->sport != sport) continue;
		if (r->dport[0] && !port_range_match(r->dport, dport)) continue;
		int ok = 1;
		for (j = 0; j < r->npos; j++) {
			int p = r->pos[j].pos < 0 ? len + r->pos[j].pos : r->pos[j].pos;
			if (p < 0 || p >= len || d[p] != r->pos[j].val) { ok = 0; break; }
		}
		if (!ok) continue;
		if (r->search[0] && !mem_has(d, len, r->search)) continue;
		return r->appid;
	}
	return 0;
}

static int app_blocked(const char *mac, int appid)
{
	int i, j;
	if (!mac) return 0;
	for (i = 0; i < g_bapps_n; i++) {
		if (strcasecmp(g_bapps[i].mac, mac) != 0) continue;
		for (j = 0; j < g_bapps[i].n; j++)
			if (g_bapps[i].appids[j] == appid) return 1;
	}
	return 0;
}

typedef struct {
	int appid;
	time_t ts;
	char ip[46];
} rec_cache_t;
static rec_cache_t g_rec[512];
static int g_rec_i = 0;

/* Return 1 if this (appid, ip) was already reported within 5 minutes.
 * The nft set keeps elements much longer, so repeated flows to the same
 * server do not need to go through the journal again. */
static int rec_seen(int appid, const char *ip)
{
	time_t now = time(NULL);
	int i;
	for (i = 0; i < 512; i++) {
		if (g_rec[i].appid != appid || g_rec[i].ts == 0) continue;
		if (strcmp(g_rec[i].ip, ip) != 0) continue;
		if (now - g_rec[i].ts < 300) return 1;
		g_rec[i].ts = now;
		return 0;
	}
	rec_cache_t *e = &g_rec[g_rec_i++ % 512];
	e->appid = appid;
	e->ts = now;
	snprintf(e->ip, sizeof(e->ip), "%s", ip);
	return 0;
}

static void rec_write(int appid, const char *ip)
{
	char buf[96];
	int n;
	if (appid <= 0 || !ip || !*ip) return;
	if (rec_seen(appid, ip)) return;
	int fd = open(RECOG_PATH, O_WRONLY | O_APPEND | O_CREAT, 0644);
	if (fd < 0) return;
	n = snprintf(buf, sizeof(buf), "%d %s\n", appid, ip);
	if (n > 0) {
		ssize_t w = write(fd, buf, n);
		(void)w;
	}
	close(fd);
}

/* HTTP/1.x Host + request path (plaintext only). */
static int http_host_path(const unsigned char *d, int len, char *host, int hmax,
                          char *path, int pmax)
{
	static const char *methods[] = {
		"GET ", "POST ", "HEAD ", "PUT ", "DELETE ", "OPTIONS ",
		"CONNECT ", "PATCH ", "PROPFIND ",
	};
	int is_http = 0, i;
	for (i = 0; i < (int)(sizeof(methods) / sizeof(methods[0])); i++) {
		size_t ml = strlen(methods[i]);
		if (len >= (int)ml && memcmp(d, methods[i], ml) == 0) { is_http = 1; break; }
	}
	if (!is_http) return 0;

	int p1 = -1, p2 = -1;
	for (i = 0; i < len && i < 1024; i++) {
		if (d[i] == ' ') {
			if (p1 < 0) p1 = i;
			else { p2 = i; break; }
		}
		if (d[i] == '\n') break;
	}
	if (p1 >= 0 && p2 > p1) {
		int n = p2 - p1 - 1;
		if (n >= pmax) n = pmax - 1;
		if (n > 0) {
			memcpy(path, d + p1 + 1, n);
			path[n] = 0;
		}
	}
	for (i = 0; i + 5 < len && i < 2048; i++) {
		if ((d[i] == 'H' || d[i] == 'h') &&
		    strncasecmp((const char *)d + i, "Host:", 5) == 0) {
			int s = i + 5;
			while (s < len && (d[s] == ' ' || d[s] == '\t')) s++;
			int e = s;
			while (e < len && d[e] != '\r' && d[e] != '\n' && e - s < hmax - 1) e++;
			memcpy(host, d + s, e - s);
			host[e - s] = 0;
			break;
		}
	}
	return 1;
}

/* Refresh IP->MAC cache.
 * /proc/net/ip6_neigh does not exist on many OpenWrt kernels, so we use
 * `ip neigh show` which returns both IPv4 and IPv6 neighbors in one go.
 * Fallback to /proc/net/arp for IPv4 if iproute2 is unavailable. */
static void neigh_refresh(void)
{
	free(g_neigh);
	g_neigh = NULL;
	g_neigh_n = 0;
	int cap = 64, n = 0;
	neit_t *arr = calloc(cap, sizeof(*arr));
	if (!arr) return;

	char line[512];

	/* Primary: `ip neigh show` covers v4 + v6.
	 * Line format: <ip> dev <iface> [lladdr <mac>] <state> */
	FILE *f = popen("ip neigh show 2>/dev/null", "r");
	if (f) {
		while (fgets(line, sizeof(line), f)) {
			char ip[46], mac[18];
			char *p = line;
			while (*p == ' ' || *p == '\t') p++;
			char *sp = strchr(p, ' ');
			if (!sp) continue;
			*sp = '\0';
			snprintf(ip, sizeof(ip), "%s", p);
			p = sp + 1;
			char *ll = strstr(p, "lladdr ");
			if (!ll) continue;            /* FAILED / NOARP entries */
			ll += 7;
			if (sscanf(ll, "%17s", mac) != 1) continue;
			if (!strchr(mac, ':') ||
			    strcmp(mac, "00:00:00:00:00:00") == 0)
				continue;
			if (n >= cap) { cap *= 2;
				arr = realloc(arr, cap * sizeof(*arr));
				if (!arr) { pclose(f); return; } }
			snprintf(arr[n].ip, sizeof(arr[n].ip), "%s", ip);
			snprintf(arr[n].mac, sizeof(arr[n].mac), "%s", mac);
			n++;
		}
		pclose(f);
	}

	/* Fallback for IPv4 only (iproute2 missing): /proc/net/arp */
	if (n == 0) {
		f = fopen("/proc/net/arp", "r");
		if (f) {
			fgets(line, sizeof(line), f);   /* header */
			while (fgets(line, sizeof(line), f)) {
				char ip[46], mac[18], flags[16];
				if (sscanf(line, "%45s %*s %15s %17s", ip, flags, mac) == 3 &&
				    strchr(mac, ':') &&
				    strcmp(mac, "00:00:00:00:00:00") != 0) {
					if (n >= cap) { cap *= 2;
						arr = realloc(arr, cap*sizeof(*arr));
						if (!arr) { fclose(f); return; } }
					snprintf(arr[n].ip, sizeof(arr[n].ip), "%s", ip);
					snprintf(arr[n].mac, sizeof(arr[n].mac), "%s", mac);
					n++;
				}
			}
			fclose(f);
		}
	}

	g_neigh = arr;
	g_neigh_n = n;
	g_neigh_ts = time(NULL);
}

/* Look up MAC for an IP, refreshing cache if stale. */
static const char *neigh_mac(const char *ip)
{
	if (!g_neigh || time(NULL) - g_neigh_ts > NEIGH_REFRESH)
		neigh_refresh();
	int i;
	for (i = 0; i < g_neigh_n; i++)
		if (strcmp(g_neigh[i].ip, ip) == 0)
			return g_neigh[i].mac;
	return NULL;
}

/* Case-insensitive suffix match: sni ends with domain (dot-anchored). */
static int sni_match(const char *sni, const char *dom)
{
	size_t sl = strlen(sni), dl = strlen(dom);
	if (sl < dl) return 0;
	if (strcasecmp(sni + sl - dl, dom) != 0) return 0;
	/* dot-anchor: either exact match or preceded by '.' */
	if (sl == dl) return 1;
	return sni[sl - dl - 1] == '.';
}

/* Check whether sni is blocked for the device with this blocklist entry. */
static int sni_blocked(blent_t *e, const char *sni)
{
	int i;
	if (!e) return 0;
	for (i = 0; i < e->ndom; i++)
		if (sni_match(sni, e->domains[i]))
			return 1;
	return 0;
}

/* ---- TLS ClientHello SNI extraction ----
 * Returns SNI length (>0) on success, 0 if no SNI / not ClientHello.
 * sni buffer must be at least 256 bytes. */
static int tls_sni(const uint8_t *d, int len, char *sni, int sni_max)
{
	int p = 0;
	if (len < 5) return 0;
	if (d[p] != 0x16) return 0;          /* Handshake record */
	p += 3;                              /* skip version */
	int rec_len = (d[p] << 8) | d[p+1]; p += 2;
	if (rec_len <= 0 || p + rec_len > len) return 0;

	if (p >= len || d[p] != 0x01) return 0;  /* ClientHello */
	p += 4;                              /* handshake type(1) + length(3) */
	if (p + 2 > len) return 0;
	p += 2;                              /* client version */
	if (p + 32 > len) return 0;
	p += 32;                             /* random */
	if (p >= len) return 0;
	int sid_len = d[p]; p += 1;          /* session id */
	if (sid_len < 0 || p + sid_len > len) return 0;
	p += sid_len;
	if (p + 2 > len) return 0;
	int cs_len = (d[p] << 8) | d[p+1]; p += 2;
	if (cs_len < 0 || p + cs_len > len) return 0;
	p += cs_len;
	if (p >= len) return 0;
	int cm_len = d[p]; p += 1;          /* compression methods */
	if (cm_len < 0 || p + cm_len > len) return 0;
	p += cm_len;
	if (p + 2 > len) return 0;
	int ext_len = (d[p] << 8) | d[p+1]; p += 2;
	if (ext_len < 0 || p + ext_len > len) return 0;

	int end = p + ext_len;
	while (p + 4 <= end) {
		int etype = (d[p] << 8) | d[p+1]; p += 2;
		int elen  = (d[p] << 8) | d[p+1]; p += 2;
		if (elen < 0 || p + elen > end) return 0;
		if (etype == 0x0000) {           /* server_name extension */
			if (elen < 5) return 0;
			int list_len = (d[p] << 8) | d[p+1]; p += 2;
			if (list_len > elen - 2) return 0;
			p += 1;                      /* name type */
			int nlen = (d[p] << 8) | d[p+1]; p += 2;
			if (nlen <= 0 || nlen > sni_max - 1 || p + nlen > end)
				return 0;
			memcpy(sni, d + p, nlen);
			sni[nlen] = '\0';
			return nlen;
		}
		p += elen;
	}
	return 0;
}

/* ---- QUIC variable-length integer ---- */
static int quic_varint(const uint8_t *d, int len, int off, uint64_t *val)
{
	if (off >= len) return -1;
	uint8_t b = d[off];
	int n = 1 << ((b >> 6) & 3);   /* 1,2,4,8 bytes */
	if (off + n > len) return -1;
	uint64_t v = b & 0x3f;
	int i;
	for (i = 1; i < n; i++)
		v = (v << 8) | d[off + i];
	*val = v;
	return n;
}

/* ByteDance private QUIC version.  Seen in Douyin/TikTok UDP/443
 * traffic; frame layout is non-standard so the CRYPTO frame cannot be
 * parsed, but the version itself is a strong Douyin signal. */
#define QUIC_VERSION_BYTEDANCE  0xff00001d

/* ---- QUIC Initial SNI extraction ----
 * QUIC v1/v2 Initial packet carries a CRYPTO frame with the TLS
 * ClientHello.  We parse the long header, skip DCID/SCID/token, find
 * CRYPTO frames, concatenate their data and call tls_sni() on it.
 * Returns: SNI length (>0) on success, 0 if no SNI / not parseable. */
static int quic_sni(const uint8_t *d, int len, char *sni, int sni_max)
{
	if (len < 7) return 0;
	if ((d[0] & 0x80) == 0) return 0;        /* short header */
	int type = (d[0] >> 4) & 0x3;
	if (type != 0x00) return 0;              /* not Initial */
	/* version at [1..4] */
	int p = 5;
	if (p >= len) return 0;
	int dcid_len = d[p]; p++;
	if (dcid_len > 20 || p + dcid_len > len) return 0;
	p += dcid_len;
	if (p >= len) return 0;
	int scid_len = d[p]; p++;
	if (scid_len > 20 || p + scid_len > len) return 0;
	p += scid_len;

	uint64_t tok_len;
	int n = quic_varint(d, len, p, &tok_len);
	if (n < 0) return 0;
	p += n;
	if (tok_len > (uint64_t)(len - p)) return 0;
	p += (int)tok_len;

	uint64_t plen;
	n = quic_varint(d, len, p, &plen);
	if (n < 0) return 0;
	p += n;
	if (plen > (uint64_t)(len - p)) return 0;
	int pend = p + (int)plen;

	/* Walk frames looking for CRYPTO (type 0x06).  PADDING (0x00)
	 * and ACK (0x01..0x03) may precede it. */
	uint8_t crypto[2048];
	int crypto_len = 0;

	while (p < pend) {
		uint64_t ftype;
		n = quic_varint(d, len, p, &ftype);
		if (n < 0) break;
		p += n;

		if (ftype == 0x00) continue;        /* PADDING */

		if (ftype == 0x06) {                /* CRYPTO */
			uint64_t off64, clen;
			n = quic_varint(d, len, p, &off64); if (n < 0) break; p += n;
			n = quic_varint(d, len, p, &clen); if (n < 0) break; p += n;
			if (p + (int)clen > pend) break;
			if ((int)off64 + (int)clen <= (int)sizeof(crypto)) {
				memcpy(crypto + off64, d + p, (int)clen);
				if ((int)off64 + (int)clen > crypto_len)
					crypto_len = (int)off64 + (int)clen;
			}
			p += (int)clen;
			if (crypto_len >= 5) break;    /* got data, try parse */
		} else if (ftype <= 0x03) {
			/* ACK frame: appears before CRYPTO in some Initials. */
			break;
		} else {
			/* Non-standard frame type — private protocol (Douyin).
			 * Stop walking; caller falls back to payload string scan. */
			break;
		}
	}
	if (crypto_len < 5) return 0;
	return tls_sni(crypto, crypto_len, sni, sni_max);
}

/* Check whether the QUIC long-header version is ByteDance's private
 * version (0xff00001d).  Only meaningful for long-header packets. */
static int quic_is_bytedance(const uint8_t *d, int len)
{
	if (len < 5) return 0;
	if ((d[0] & 0x80) == 0) return 0;        /* short header */
	uint32_t ver = ((uint32_t)d[1] << 24) | ((uint32_t)d[2] << 16) |
	               ((uint32_t)d[3] << 8) | (uint32_t)d[4];
	return ver == QUIC_VERSION_BYTEDANCE;
}

/* Search a binary payload for any blocked domain (plaintext occurrence).
 * Douyin's private UDP/443 protocol carries some fields in the clear;
 * the CRYPTO payload is encrypted but control/handshake frames may
 * contain the SNI hostname as an ASCII string. */
static int payload_has_blocked_domain(const uint8_t *d, int len, blent_t *be)
{
	if (!be || len <= 0) return 0;
	int i;
	for (i = 0; i < be->ndom; i++) {
		const char *dom = be->domains[i];
		size_t dl = strlen(dom);
		if (dl == 0 || (int)dl > len) continue;
		/* simple needle-in-haystack */
		int j;
		for (j = 0; j + (int)dl <= len; j++) {
			if (strncasecmp((const char *)(d + j), dom, dl) == 0)
				return 1;
		}
	}
	return 0;
}

/* ---- flow cache ---- */
typedef struct {
	uint32_t hash;
	int      verdict;      /* NF_ACCEPT / NF_DROP / 0 = pending */
	time_t   expires;
} fcent_t;

static fcent_t g_cache[FLOW_CACHE_MAX];

static uint32_t flow_hash(int family, const void *src, const void *dst,
                          uint16_t sp, uint16_t dp, uint8_t proto)
{
	/* normalize: always put the smaller IP first so both directions
	 * share one entry.  We only set verdict on the client->server
	 * direction; reverse packets inherit it. */
	uint32_t a = 0, b = 0;
	int i;
	if (family == AF_INET) {
		for (i = 0; i < 4; i++) a = (a << 8) | ((const uint8_t*)src)[i];
		for (i = 0; i < 4; i++) b = (b << 8) | ((const uint8_t*)dst)[i];
	} else {
		const uint32_t *s = src, *d = dst;
		for (i = 0; i < 4; i++) { a ^= s[i]; b ^= d[i]; }
	}
	if (a > b) { const void *t = src; src = dst; dst = t;
	             uint16_t tp = sp; sp = dp; dp = tp; }
	uint32_t h = proto * 2654435761u;
	const uint8_t *p = src;
	for (i = 0; i < (family == AF_INET ? 4 : 16); i++)
		h = h * 31 + p[i];
	p = dst;
	for (i = 0; i < (family == AF_INET ? 4 : 16); i++)
		h = h * 31 + p[i];
	h = h * 31 + sp;
	h = h * 31 + dp;
	return h % FLOW_CACHE_MAX;
}

static int cache_get(uint32_t h, time_t now)
{
	if (g_cache[h].verdict == 0) return -1;
	if (g_cache[h].expires < now) { g_cache[h].verdict = 0; return -1; }
	return g_cache[h].verdict;
}

static void cache_put(uint32_t h, int verdict, time_t now)
{
	g_cache[h].verdict = verdict;
	g_cache[h].expires = now + FLOW_TTL;
}

/* ---- NFQUEUE callback ---- */
static int cb(struct nfq_q_handle *qh, struct nfgenmsg *nfmsg,
              struct nfq_data *nfa, void *data)
{
	(void)nfmsg; (void)data;
	struct nfqnl_msg_packet_hdr *ph = nfq_get_msg_packet_hdr(nfa);
	if (!ph) return 0;
	uint32_t id = ntohl(ph->packet_id);

	unsigned char *payload = NULL;
	int plen = nfq_get_payload(nfa, &payload);
	if (plen <= 0) {
		nfq_set_verdict(qh, id, NF_ACCEPT, 0, NULL);
		return 0;
	}

	int family = ntohs(ph->hw_protocol);
	int v6 = (family == 0x86dd);
	const void *saddr, *daddr;
	uint8_t proto;
	int l4off;

	if (v6) {
		if (plen < (int)sizeof(struct ipv6hdr)) goto accept;
		const struct ipv6hdr *ip = (const void *)payload;
		saddr = &ip->saddr;
		daddr = &ip->daddr;
		proto = ip->nexthdr;
		l4off = sizeof(struct ipv6hdr);
	} else {
		if (plen < (int)sizeof(struct iphdr)) goto accept;
		const struct iphdr *ip = (const void *)payload;
		if (ip->ihl < 5) goto accept;
		l4off = ip->ihl * 4;
		saddr = &ip->saddr;
		daddr = &ip->daddr;
		proto = ip->protocol;
	}
	if (l4off >= plen) goto accept;

	uint16_t sport = 0, dport = 0;
	if (proto == IPPROTO_TCP) {
		const struct tcphdr *tcp = (const void *)(payload + l4off);
		if (l4off + (int)sizeof(struct tcphdr) > plen) goto accept;
		sport = ntohs(tcp->source);
		dport = ntohs(tcp->dest);
		int tcp_hlen = tcp->doff * 4;
		if (tcp_hlen < (int)sizeof(struct tcphdr)) goto accept;
		int payoff = l4off + tcp_hlen;
		int paylen = plen - payoff;

		uint32_t h = flow_hash(v6 ? AF_INET6 : AF_INET,
			saddr, daddr, sport, dport, proto);
		time_t now = time(NULL);
		int v = cache_get(h, now);
		if (v >= 0) { nfq_set_verdict(qh, id, v, 0, NULL); return 0; }

		/* No payload -> not ClientHello yet; accept WITHOUT marking
		 * so the real ClientHello still gets inspected next round. */
		if (paylen <= 0) {
			nfq_set_verdict(qh, id, NF_ACCEPT, 0, NULL);
			return 0;
		}

		char sni[256] = "";
		char host[256] = "", path[512] = "", dstip[46];
		blent_t *be = NULL;
		char ipstr[46];
		if (v6) inet_ntop(AF_INET6, saddr, ipstr, sizeof(ipstr));
		else    inet_ntop(AF_INET, saddr, ipstr, sizeof(ipstr));
		if (v6) inet_ntop(AF_INET6, daddr, dstip, sizeof(dstip));
		else    inet_ntop(AF_INET, daddr, dstip, sizeof(dstip));
		const char *mac = neigh_mac(ipstr);
		if (mac) be = bl_find_mac(mac);

		int appid = 0;
		int snilen = tls_sni(payload + payoff, paylen, sni, sizeof(sni));
		if (snilen > 0) {
			snprintf(host, sizeof(host), "%s", sni);
			appid = sig_text_match(g_urls, g_url_n, host);
		} else if (http_host_path(payload + payoff, paylen, host, sizeof(host),
		                          path, sizeof(path))) {
			appid = sig_text_match(g_urls, g_url_n, host);
			if (!appid) appid = sig_text_match(g_reqs, g_req_n, path);
		}
		if (!appid)
			appid = sig_dict_match(payload + payoff, paylen, IPPROTO_TCP, sport, dport);
		if (appid > 0) {
			rec_write(appid, dstip);
			if (app_blocked(mac, appid)) {
				cache_put(h, NF_DROP, now);
				nfq_set_verdict2(qh, id, NF_DROP, 0x2, 0, NULL);
				return 0;
			}
		}
		if (snilen > 0 && be && sni_blocked(be, sni)) {
			cache_put(h, NF_DROP, now);
			nfq_set_verdict2(qh, id, NF_DROP, 0x2, 0, NULL);
			return 0;
		}
		/* Recognized or no further useful payload: accept & mark to skip. */
		cache_put(h, NF_ACCEPT, now);
		nfq_set_verdict2(qh, id, NF_ACCEPT, 0x1, 0, NULL);
		return 0;

	} else if (proto == IPPROTO_UDP) {
		const struct udphdr *udp = (const void *)(payload + l4off);
		if (l4off + (int)sizeof(struct udphdr) > plen) goto accept;
		sport = ntohs(udp->source);
		dport = ntohs(udp->dest);
		int payoff = l4off + sizeof(struct udphdr);
		int paylen = plen - payoff;

		uint32_t h = flow_hash(v6 ? AF_INET6 : AF_INET,
			saddr, daddr, sport, dport, proto);
		time_t now = time(NULL);
		int v = cache_get(h, now);
		if (v >= 0) { nfq_set_verdict(qh, id, v, 0, NULL); return 0; }

		char sni[256] = "";
		char ipstr[46], dstip[46];
		blent_t *be = NULL;
		if (v6) inet_ntop(AF_INET6, saddr, ipstr, sizeof(ipstr));
		else    inet_ntop(AF_INET, saddr, ipstr, sizeof(ipstr));
		if (v6) inet_ntop(AF_INET6, daddr, dstip, sizeof(dstip));
		else    inet_ntop(AF_INET, daddr, dstip, sizeof(dstip));
		const char *mac = neigh_mac(ipstr);
		if (mac) be = bl_find_mac(mac);

		int snilen = 0;
		if (paylen > 0)
			snilen = quic_sni(payload + payoff, paylen, sni, sizeof(sni));

		int appid = 0;
		if (snilen > 0)
			appid = sig_text_match(g_urls, g_url_n, sni);
		if (!appid && paylen > 0)
			appid = sig_dict_match(payload + payoff, paylen, IPPROTO_UDP, sport, dport);
		if (appid > 0) {
			rec_write(appid, dstip);
		}

		int blocked = appid > 0 && app_blocked(mac, appid);
		if (!blocked && snilen > 0 && be && sni_blocked(be, sni)) {
			blocked = 1;
		} else if (!blocked && appid == 0 && be && paylen > 0) {
			/* SNI not available on a NEW UDP/443 flow.
			 * A standard QUIC Initial always carries an SNI in its
			 * CRYPTO frame.  snilen==0 therefore means this is a
			 * non-standard/private protocol — Douyin uses a private
			 * QUIC variant (version 0xff00001d and also v1-looking
			 * headers with non-standard frame types) whose CRYPTO
			 * payload is encrypted and unparseable.  For a MAC that
			 * is under app-control, drop these UDP/443 flows. */
			if (dport == 443)
				blocked = 1;
			else if (quic_is_bytedance(payload + payoff, paylen))
				blocked = 1;
			else if (payload_has_blocked_domain(
			                 payload + payoff, paylen, be))
				blocked = 1;
		}

		if (blocked) {
			cache_put(h, NF_DROP, now);
			nfq_set_verdict2(qh, id, NF_DROP, 0x2, 0, NULL);
			return 0;
		}
		cache_put(h, NF_ACCEPT, now);
		nfq_set_verdict2(qh, id, NF_ACCEPT, 0x1, 0, NULL);
		return 0;
	}

accept:
	nfq_set_verdict(qh, id, NF_ACCEPT, 0, NULL);
	return 0;
}

static void on_signal(int sig)
{
	if (sig == SIGHUP) g_reload = 1;
	else g_stop = 1;
}

int main(int argc, char **argv)
{
	(void)argc; (void)argv;
	struct nfq_handle *h = nfq_open();
	if (!h) { perror("nfq_open"); return 1; }

	if (nfq_unbind_pf(h, AF_INET) < 0)
		fprintf(stderr, "nfq_unbind_pf v4: %s\n", strerror(errno));
	if (nfq_bind_pf(h, AF_INET) < 0) { perror("nfq_bind_pf v4"); return 1; }
	if (nfq_unbind_pf(h, AF_INET6) < 0)
		fprintf(stderr, "nfq_unbind_pf v6: %s\n", strerror(errno));
	if (nfq_bind_pf(h, AF_INET6) < 0) { perror("nfq_bind_pf v6"); return 1; }

	struct nfq_q_handle *qh = nfq_create_queue(h, DPI_QUEUE_NUM, cb, NULL);
	if (!qh) { perror("nfq_create_queue"); return 1; }
	if (nfq_set_mode(qh, NFQNL_COPY_PACKET, 0xffff) < 0) {
		perror("nfq_set_mode");
		return 1;
	}

	/* Use sigaction without SA_RESTART so blocking recv/poll is
	 * interrupted by SIGHUP/SIGTERM.  signal() semantics vary across
	 * libcs; sigaction is deterministic. */
	struct sigaction sa;
	memset(&sa, 0, sizeof(sa));
	sa.sa_handler = on_signal;
	sigemptyset(&sa.sa_mask);
	sa.sa_flags = 0;            /* no SA_RESTART */
	sigaction(SIGHUP, &sa, NULL);
	sigaction(SIGTERM, &sa, NULL);
	sigaction(SIGINT, &sa, NULL);

	mkdir("/tmp/wifiroam", 0755);
	bl_load();
	sig_load();
	bapps_load();
	syslog(LOG_INFO, "DPI started: blocklist %d, signatures %d urls/%d reqs/%d dict, blocked-apps %d",
	       g_bl_n, g_url_n, g_req_n, g_rule_n, g_bapps_n);

	/* Write our own PID file so the controller can signal us reliably.
	 * (The shell that launched us may record the wrong PID if there is
	 * any wrapper/redirection in between.) */
	{
		FILE *pf = fopen("/tmp/wifiroam-dpi.pid", "w");
		if (pf) { fprintf(pf, "%d\n", (int)getpid()); fclose(pf); }
	}

	int fd = nfq_fd(h);
	char buf[65536];
	time_t last_bl_check = time(NULL);
	struct pollfd pfd = { .fd = fd, .events = POLLIN };
	while (!g_stop) {
		if (g_reload) {
			bl_load();
			sig_load();
			bapps_load();
			memset(g_rec, 0, sizeof(g_rec));
			g_rec_i = 0;
			g_reload = 0;
			syslog(LOG_INFO, "DPI reloaded: blocklist %d, signatures %d/%d/%d, blocked-apps %d",
			       g_bl_n, g_url_n, g_req_n, g_rule_n, g_bapps_n);
		}
		/* Safety net: poll with timeout so we periodically re-check
		 * the blocklist mtime even if SIGHUP was missed. */
		int pr = poll(&pfd, 1, BL_CHECK_INTERVAL * 1000);
		if (pr < 0) {
			if (errno == EINTR) continue;
			break;
		}
		time_t now = time(NULL);
		if (now - last_bl_check >= BL_CHECK_INTERVAL) {
			if (bl_mtime_changed()) {
				bl_load();
				syslog(LOG_INFO, "DPI auto-reloaded: blocklist %d entries", g_bl_n);
			}
			if (sig_mtime_changed()) {
				sig_load();
				memset(g_rec, 0, sizeof(g_rec));
				g_rec_i = 0;
			}
			if (bapps_mtime_changed()) bapps_load();
			last_bl_check = now;
		}
		if (pr == 0) continue;     /* timeout, no packets */
		if (!(pfd.revents & POLLIN)) continue;
		int rv = recv(fd, buf, sizeof(buf), 0);
		if (rv < 0) {
			if (errno == EINTR) continue;
			break;
		}
		nfq_handle_packet(h, buf, rv);
	}

	nfq_destroy_queue(qh);
	nfq_close(h);
	bl_free();
	sig_free();
	bapps_free();
	return 0;
}
