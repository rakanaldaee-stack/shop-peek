// Small command-line driver, used to test the engine against a real Android system.
#include "../Engine/AdbEngine.h"
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <sstream>
#include <string>

static std::string slurp(const char *path) {
    std::ifstream in(path);
    std::stringstream out;
    out << in.rdbuf();
    return out.str();
}

int main(int argc, char **argv) {
    std::string mode = argc > 1 ? argv[1] : "";
    char err[512] = "", guid[256] = "";
    if (mode == "keygen" && argc == 3) {
        char *pem = ap_generate_key();
        std::ofstream(argv[2]) << pem;
        ap_free(pem);
        return 0;
    }
    if (argc < 6) return 2;
    std::string key = slurp(argv[2]);
    const char *host = argv[3];
    int port = atoi(argv[4]);
    if (mode == "pair") {
        int rc = ap_pair(host, port, argv[5], key.c_str(), "test@pocket", guid, sizeof guid, err, sizeof err);
        printf("pair rc=%d guid=%s err=%s\n", rc, guid, err);
        return rc;
    }
    int code = 0;
    ap_conn *conn = ap_connect(host, port, key.c_str(), "test@pocket", 60000,
                               [](void *) { fprintf(stderr, "PROMPT\n"); }, nullptr, &code, err, sizeof err);
    if (!conn) {
        fprintf(stderr, "connect code=%d err=%s\n", code, err);
        return code;
    }
    fprintf(stderr, "banner=%s\n", ap_banner(conn));
    int rc = 0;
    if (mode == "run") {
        ap_stream *s = ap_open(conn, argv[5], 10000);
        if (!s) {
            fprintf(stderr, "refused\n");
            rc = 9;
        } else {
            static char buffer[65536];
            long n;
            while ((n = ap_read(s, buffer, sizeof buffer, 30000)) > 0) fwrite(buffer, 1, size_t(n), stdout);
            if (n < 0) rc = 6;
            ap_close(s);
        }
    } else if (mode == "push" && argc == 7) {
        rc = ap_push(conn, argv[5], argv[6], nullptr, nullptr, err, sizeof err);
        fprintf(stderr, "push rc=%d %s\n", rc, err);
    } else if (mode == "tty") {
        // Interactive shell: type a line, read until the answer shows up.
        ap_stream *s = ap_open(conn, "shell:", 10000);
        std::string line = std::string(argv[5]) + "\n", all;
        ap_write(s, line.data(), line.size(), 5000);
        char buffer[4096];
        long n;
        while ((n = ap_read(s, buffer, sizeof buffer, 3000)) > 0) all.append(buffer, size_t(n));
        printf("%s\n", all.c_str());
        ap_close(s);
    }
    ap_release(conn);
    return rc;
}
