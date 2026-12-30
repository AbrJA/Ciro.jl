#define _GNU_SOURCE
#include <liburing.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <unistd.h>
#include <arpa/inet.h>
#include <sys/socket.h>
#include <netinet/tcp.h>
#include <errno.h>
#include <signal.h>
#include <sys/eventfd.h>

#define BUFFER_SIZE 65536
#define CIRO_ABI_VERSION 2

/* ABI handshake checked by Backend.__init__; bump when signatures/layout
 * assumptions visible to Julia change. */
int ciro_abi_version(void) { return CIRO_ABI_VERSION; }

typedef enum { ACCEPT, READ, WRITE, WAKE } op_type;

typedef struct {
    op_type type;
    int fd;
    char buffer[BUFFER_SIZE];
    struct sockaddr_in addr;
    socklen_t addr_len;
} conn_t;

/* Sentinel completion target for the eventfd wake read. Its first field has
 * the same layout/offset as conn_t::type so get_conn_op_type reports WAKE;
 * Julia recognizes it by op_type instead of a NULL user_data sentinel. */
typedef struct {
    op_type type;
} wake_t;

struct engine_state {
    struct io_uring ring;
    int server_fd;
    int wake_fd;
    wake_t wake;
    uint64_t wake_buf;
};

static inline struct io_uring_sqe* get_sqe_submit_retry(struct io_uring* ring) {
    struct io_uring_sqe* sqe = io_uring_get_sqe(ring);
    if (sqe) return sqe;
    if (io_uring_submit(ring) < 0) return NULL;
    return io_uring_get_sqe(ring);
}

conn_t* create_connection() {
    return (conn_t*)calloc(1, sizeof(conn_t));
}

void free_connection(conn_t* conn) {
    free(conn);
}

// Accessors for Julia (conn_t is opaque from Julia's perspective)
int get_conn_op_type(conn_t* conn) { return (int)conn->type; }
int get_conn_fd(conn_t* conn) { return conn->fd; }
char* get_conn_buffer(conn_t* conn) { return conn->buffer; }
int get_conn_buffer_size() { return BUFFER_SIZE; }
void set_conn_op_type(conn_t* conn, int t) { conn->type = (op_type)t; }
void set_conn_fd(conn_t* conn, int fd) { conn->fd = fd; }

static void set_tcp_nodelay(int fd) {
    int flag = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &flag, sizeof(flag));
}

// Bind to `host` (IPv4 literal; NULL/""/"0.0.0.0" means INADDR_ANY).
// Returns the listening fd, or -1 on failure.
int setup_server_socket(const char* host, int port, int backlog) {
    int server_fd = socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK, 0);
    if (server_fd < 0) {
        perror("socket");
        return -1;
    }

    int opt = 1;
    if (setsockopt(server_fd, SOL_SOCKET, SO_REUSEADDR, &opt, sizeof(opt))) {
        perror("setsockopt reuseaddr");
        close(server_fd);
        return -1;
    }

    // Enable SO_REUSEPORT for multithreaded load balancing
    if (setsockopt(server_fd, SOL_SOCKET, SO_REUSEPORT, &opt, sizeof(opt))) {
        perror("setsockopt reuseport");
        close(server_fd);
        return -1;
    }

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons(port);

    if (host == NULL || host[0] == '\0' || strcmp(host, "0.0.0.0") == 0) {
        addr.sin_addr.s_addr = INADDR_ANY;
    } else if (inet_pton(AF_INET, host, &addr.sin_addr) != 1) {
        fprintf(stderr, "ciro: invalid IPv4 bind host '%s'\n", host);
        close(server_fd);
        return -1;
    }

    if (bind(server_fd, (struct sockaddr*)&addr, sizeof(addr)) < 0) {
        perror("bind");
        close(server_fd);
        return -1;
    }

    if (listen(server_fd, backlog > 0 ? backlog : 8192) < 0) {
        perror("listen");
        close(server_fd);
        return -1;
    }

    signal(SIGPIPE, SIG_IGN);

    return server_fd;
}

// Queue a read on the per-engine eventfd; completing it wakes the event loop.
// Caller submits the SQE (init_engine submits the initial read).
// Returns 0 on success, -1 if it could not be queued.
int queue_wakeup_read(struct engine_state* state) {
    struct io_uring_sqe *sqe = get_sqe_submit_retry(&state->ring);
    if (!sqe) return -1;
    state->wake.type = WAKE;
    io_uring_prep_read(sqe, state->wake_fd, &state->wake_buf,
                       sizeof(state->wake_buf), 0);
    io_uring_sqe_set_data(sqe, &state->wake);
    return 0;
}

// Wake an engine blocked in wait_completion from any thread.
// Non-blocking; EAGAIN means the counter is already saturated (wake pending).
int wake_engine(struct engine_state* state) {
    uint64_t one = 1;
    ssize_t n;
    do {
        n = write(state->wake_fd, &one, sizeof(one));
    } while (n < 0 && errno == EINTR);
    if (n == (ssize_t)sizeof(one)) return 0;
    if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) return 0;
    return -1;
}

// Returns NULL on failure.
struct engine_state* init_engine(const char* host, int port, int backlog, int queue_depth) {
    struct engine_state* state = malloc(sizeof(struct engine_state));
    if (!state) {
        return NULL;
    }
    state->server_fd = -1;
    state->wake_fd = -1;

    state->wake_fd = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
    if (state->wake_fd < 0) {
        free(state);
        return NULL;
    }

    state->server_fd = setup_server_socket(host, port, backlog);
    if (state->server_fd < 0) {
        close(state->wake_fd);
        free(state);
        return NULL;
    }

    // Plain init — avoid COOP_TASKRUN which conflicts with Julia's signal handlers
    int ret = io_uring_queue_init(queue_depth, &state->ring, 0);
    if (ret < 0) {
        close(state->server_fd);
        close(state->wake_fd);
        free(state);
        return NULL;
    }

    // Arm the wake read before returning so the first wait can be interrupted.
    if (queue_wakeup_read(state) != 0 || io_uring_submit(&state->ring) < 0) {
        io_uring_queue_exit(&state->ring);
        close(state->server_fd);
        close(state->wake_fd);
        free(state);
        return NULL;
    }

    return state;
}

void cleanup_engine(struct engine_state* state) {
    if (!state) return;
    io_uring_queue_exit(&state->ring);
    if (state->server_fd >= 0) {
        close(state->server_fd);
    }
    if (state->wake_fd >= 0) {
        close(state->wake_fd);
    }
    free(state);
}

// Queue a write request - ZERO COPY
// Caller (Julia) MUST ensure data stays alive until completion!
// Returns 0 on success, -1 if it could not be queued.
int queue_write(struct engine_state* state, conn_t* conn, const char* data, int len) {
    struct io_uring_sqe *sqe = get_sqe_submit_retry(&state->ring);
    if (!sqe) return -1;
    conn->type = WRITE;

    io_uring_prep_write(sqe, conn->fd, data, len, 0);
    io_uring_sqe_set_data(sqe, conn);
    return 0;
}

int submit_pending(struct engine_state* state) {
    return io_uring_submit(&state->ring);
}

// Wait for completion — no signal mask overhead (EINTR is handled by retry)
conn_t* wait_completion(struct engine_state* state, int* res, unsigned int* flags, int timeout_ms) {
    struct io_uring_cqe *cqe;
    struct __kernel_timespec ts = {
        .tv_sec = timeout_ms / 1000,
        .tv_nsec = (long long)(timeout_ms % 1000) * 1000000
    };

    int ret;
    do {
        ret = io_uring_wait_cqe_timeout(&state->ring, &cqe, &ts);
    } while (ret == -EINTR);

    if (ret < 0) {
        return NULL;
    }

    conn_t* conn = (conn_t*)io_uring_cqe_get_data(cqe);
    *res = cqe->res;
    *flags = cqe->flags;
    io_uring_cqe_seen(&state->ring, cqe);
    return conn;
}

// Returns 0 on success, -1 if it could not be queued.
int accept_and_queue_read(struct engine_state* state, conn_t* conn, int client_fd) {
    set_tcp_nodelay(client_fd);   // must happen before first read
    conn->fd = client_fd;
    conn->type = READ;

    struct io_uring_sqe *sqe = get_sqe_submit_retry(&state->ring);
    if (!sqe) return -1;
    io_uring_prep_read(sqe, client_fd, conn->buffer, BUFFER_SIZE, 0);
    io_uring_sqe_set_data(sqe, conn);
    return 0;
}

// io_uring multishot accept (kernel 5.19+)
// Returns 0 on success, -1 if it could not be queued.
int queue_multishot_accept(struct engine_state* state, conn_t* conn) {
    struct io_uring_sqe *sqe = get_sqe_submit_retry(&state->ring);
    if (!sqe) return -1;

    conn->type = ACCEPT;
    io_uring_prep_multishot_accept(sqe, state->server_fd, NULL, NULL, 0);
    io_uring_sqe_set_data(sqe, conn);
    return io_uring_submit(&state->ring) < 0 ? -1 : 0;
}

// Non-blocking check for completions
conn_t* poll_completion(struct engine_state* state, int* res, unsigned int* flags) {
    struct io_uring_cqe *cqe;
    int ret = io_uring_peek_cqe(&state->ring, &cqe);
    if (ret < 0) return NULL;

    conn_t* conn = (conn_t*)io_uring_cqe_get_data(cqe);
    *res = cqe->res;
    *flags = cqe->flags;

    io_uring_cqe_seen(&state->ring, cqe);
    return conn;
}

// Queue read after write completion (keep-alive path).
// Returns 0 on success, -1 if it could not be queued.
int queue_read_reuse(struct engine_state* state, conn_t* conn) {
    conn->type = READ;
    struct io_uring_sqe *sqe = get_sqe_submit_retry(&state->ring);
    if (!sqe) return -1;
    io_uring_prep_read(sqe, conn->fd, conn->buffer, BUFFER_SIZE, 0);
    io_uring_sqe_set_data(sqe, conn);
    return 0;
}

// Compile: gcc -shared -fPIC -O3 -o ./lib/ciro.so ./lib/ciro.c -luring
