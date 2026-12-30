/* SPDX-License-Identifier: GPL-2.0-only */
/*
 * Can the graphics chip draw? f62-graphics asks before the shell is started with it. This
 * draws pictures whose every point is known, and compares.
 *
 *   gpu-test chip          off the screen
 *   gpu-test screen        into pictures of the screen's driver, as ztMETRO does, and reads what
 *                          the screen would get. Nothing is shown
 *   gpu-test speed [<s>]   how many full pictures a second, with one to four layers
 *   gpu-test ... any       without the chip as well (the processor draws, on the PC)
 *
 *	cc -O2 -Wall -Wextra -o gpu-test gpu-test.c -lEGL -lGLESv2 -lgbm
 */
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES3/gl3.h>
#include <GLES2/gl2ext.h>
#include <drm/drm.h>
#include <fcntl.h>
#include <gbm.h>
#include <linux/dma-buf.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

enum { W = 1080, H = 2400, PICTURES = 6, ACROSS = 24, DOWN = 48, SIDE = 512, TARGETS = 3 };

static int any;
static struct gbm_device *gbm;
static EGLDisplay display;
static const char *renderer;

static void stop(const char *what)
{
	printf("STOP: %s (EGL %#x, GL %#x)\n", what, eglGetError(), renderer ? glGetError() : 0);
	exit(1);
}

static double now_ms(void)
{
	struct timespec t;

	clock_gettime(CLOCK_MONOTONIC, &t);
	return t.tv_sec * 1e3 + t.tv_nsec / 1e6;
}

/* the device of this driver among /dev/dri/<kind><first>... */
static int device(const char *kind, int first, const char *driver)
{
	for (int i = first; i < first + 8; i++) {
		char path[32], name[32] = "";
		struct drm_version v = { .name = name, .name_len = sizeof(name) - 1 };
		int fd;

		snprintf(path, sizeof(path), "/dev/dri/%s%d", kind, i);
		fd = open(path, O_RDWR | O_CLOEXEC);
		if (fd >= 0 && !ioctl(fd, DRM_IOCTL_VERSION, &v) && !strcmp(name, driver))
			return fd;
		if (fd >= 0)
			close(fd);
	}
	return -1;
}

static void begin(int fd)
{
	static const EGLint version[] = { EGL_CONTEXT_MAJOR_VERSION, 3, EGL_NONE };
	EGLContext context;

	/* the same as ztMETRO's, and nothing is written to the storage */
	setenv("PAN_MESA_DEBUG", "noafbc,linear", 0);
	setenv("MESA_SHADER_CACHE_DISABLE", "true", 1);
	if (fd >= 0) {
		gbm = gbm_create_device(fd);
		if (!gbm)
			stop("no GBM");
		display = eglGetPlatformDisplay(EGL_PLATFORM_GBM_KHR, gbm, NULL);
	} else {
		display = eglGetPlatformDisplay(EGL_PLATFORM_SURFACELESS_MESA, EGL_DEFAULT_DISPLAY, NULL);
	}
	if (!display || !eglInitialize(display, NULL, NULL) || !eglBindAPI(EGL_OPENGL_ES_API))
		stop("no EGL");
	context = eglCreateContext(display, EGL_NO_CONFIG_KHR, EGL_NO_CONTEXT, version);
	if (!context || !eglMakeCurrent(display, EGL_NO_SURFACE, EGL_NO_SURFACE, context))
		stop("no OpenGL ES 3");
	renderer = (const char *)glGetString(GL_RENDERER);
	if (!any && !strstr(renderer, "Mali")) {
		printf("STOP: not the graphics chip but %s\n", renderer);
		exit(1);
	}
}

/* --- what it draws into --- */

static struct target {
	GLuint fbo;
	const uint8_t *memory;	/* of a picture the screen could show */
	int fd, line;
} targets[TARGETS];

static void make_target(struct target *t, int screen)
{
	PFNEGLCREATEIMAGEKHRPROC create = (PFNEGLCREATEIMAGEKHRPROC)eglGetProcAddress("eglCreateImageKHR");
	PFNGLEGLIMAGETARGETRENDERBUFFERSTORAGEOESPROC storage =
		(PFNGLEGLIMAGETARGETRENDERBUFFERSTORAGEOESPROC)eglGetProcAddress("glEGLImageTargetRenderbufferStorageOES");
	GLuint at;

	glGenFramebuffers(1, &t->fbo);
	glBindFramebuffer(GL_FRAMEBUFFER, t->fbo);
	if (screen) {
		struct gbm_bo *bo = gbm_bo_create(gbm, W, H, GBM_FORMAT_XRGB8888, GBM_BO_USE_SCANOUT | GBM_BO_USE_RENDERING);
		EGLImageKHR image;

		if (!bo)
			stop("the screen's driver has no picture for it");
		t->fd = gbm_bo_get_fd(bo);
		t->line = gbm_bo_get_stride(bo);
		image = create(display, EGL_NO_CONTEXT, EGL_LINUX_DMA_BUF_EXT, NULL, (const EGLint[]) {
			EGL_WIDTH, W, EGL_HEIGHT, H, EGL_LINUX_DRM_FOURCC_EXT, GBM_FORMAT_XRGB8888, EGL_DMA_BUF_PLANE0_FD_EXT, t->fd,
			EGL_DMA_BUF_PLANE0_OFFSET_EXT, 0, EGL_DMA_BUF_PLANE0_PITCH_EXT, t->line, EGL_NONE });
		if (!image)
			stop("it cannot draw into the screen's pictures");
		glGenRenderbuffers(1, &at);
		glBindRenderbuffer(GL_RENDERBUFFER, at);
		storage(GL_RENDERBUFFER, image);
		glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, at);
		t->memory = mmap(NULL, t->line * H, PROT_READ, MAP_SHARED, t->fd, 0);
		if (t->memory == MAP_FAILED)
			stop("the screen's pictures cannot be read");
	} else {
		glGenTextures(1, &at);
		glBindTexture(GL_TEXTURE_2D, at);
		glTexStorage2D(GL_TEXTURE_2D, 1, GL_RGBA8, W, H);
		glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, at, 0);
	}
	if (glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE)
		stop("it cannot draw there");
}

/* --- what it draws: a pattern, 1152 small squares over it, and a half-transparent picture --- */

static const char *const corner_code = "#version 300 es\n"
	"void main() { gl_Position = vec4(vec2(gl_VertexID & 1, gl_VertexID >> 1) * 4.0 - 1.0, 0, 1); }";
static const char *const pattern_code = "#version 300 es\n"
	"precision highp float; precision highp int; uniform int k; out vec4 c;\n"
	"void main() { ivec2 p = ivec2(gl_FragCoord.xy);\n"
	"	c = vec4(vec3((ivec3(p.x + k * 7, p.y + k * 13, p.x * 3 + p.y * 5 + k)) & 255) / 255.0, 1); }";
static const char *const square_code = "#version 300 es\n"
	"in vec2 at; in vec4 colour; out vec4 v; void main() { v = colour; gl_Position = vec4(at / vec2(540, 1200) - 1.0, 0, 1); }";
static const char *const plain_code = "#version 300 es\n"
	"precision mediump float; in vec4 v; out vec4 c; void main() { c = v; }";
static const char *const picture_code = "#version 300 es\n"
	"precision highp float; uniform sampler2D t; in vec4 v; out vec4 c; void main() { c = vec4(texture(t, v.xy).rgb, 0.5); }";

static GLuint pattern, squares, picture, square_data, picture_data, texture;

static GLuint program(const char *vertex, const char *fragment)
{
	GLuint p = glCreateProgram();
	GLint ok;

	for (int i = 0; i < 2; i++) {
		GLuint s = glCreateShader(i ? GL_FRAGMENT_SHADER : GL_VERTEX_SHADER);

		glShaderSource(s, 1, i ? &fragment : &vertex, NULL);
		glCompileShader(s);
		glAttachShader(p, s);
	}
	glBindAttribLocation(p, 0, "at");
	glBindAttribLocation(p, 1, "colour");
	glLinkProgram(p);
	glGetProgramiv(p, GL_LINK_STATUS, &ok);
	if (!ok)
		stop("a program for the chip was not built");
	return p;
}

static uint32_t hash(uint32_t n) { return (n * 2654435761u ^ n * 40503u << 7) >> 5 & 0xffffff; }
static uint32_t texel(int x, int y) { return ((x ^ y) & 255) | (x * y >> 3 & 255) << 8 | ((x + 2 * y) & 255) << 16; }

static float *corners(float *v, float x, float y, float w, float h, const float c[4], int as_place)
{
	static const float at[6][2] = { { 0, 0 }, { 1, 0 }, { 0, 1 }, { 0, 1 }, { 1, 0 }, { 1, 1 } };

	for (int i = 0; i < 6; i++) {
		*v++ = x + at[i][0] * w;
		*v++ = y + at[i][1] * h;
		for (int j = 0; j < 4; j++)
			*v++ = as_place ? (j < 2 ? at[i][j] : 1) : c[j];
	}
	return v;
}

static void make_things(void)
{
	static float v[ACROSS * DOWN * 36], *end = v;
	uint32_t *t = malloc(SIDE * SIDE * 4);

	pattern = program(corner_code, pattern_code);
	squares = program(square_code, plain_code);
	picture = program(square_code, picture_code);
	for (int n = 0; n < ACROSS * DOWN; n++) {
		uint32_t c = hash(n);

		end = corners(end, n % ACROSS * 45 + 10, n / ACROSS * 50 + 10, 25, 25,
			      (const float[]) { (c & 255) / 255.f, (c >> 8 & 255) / 255.f, (c >> 16) / 255.f, 1 }, 0);
	}
	glGenBuffers(1, &square_data);
	glBindBuffer(GL_ARRAY_BUFFER, square_data);
	glBufferData(GL_ARRAY_BUFFER, sizeof(v), v, GL_STATIC_DRAW);
	glGenBuffers(1, &picture_data);
	for (int i = 0; i < SIDE * SIDE; i++)
		t[i] = texel(i % SIDE, i / SIDE) | 0xffu << 24;
	glGenTextures(1, &texture);
	glBindTexture(GL_TEXTURE_2D, texture);
	glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, SIDE, SIDE, 0, GL_RGBA, GL_UNSIGNED_BYTE, t);
	glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
	glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
	free(t);
	glEnableVertexAttribArray(0);
	glEnableVertexAttribArray(1);
	glBlendFunc(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA);
}

static void triangles(GLuint p, GLuint data, int n)
{
	glUseProgram(p);
	glBindTexture(GL_TEXTURE_2D, texture);
	glBindBuffer(GL_ARRAY_BUFFER, data);
	glVertexAttribPointer(0, 2, GL_FLOAT, 0, 24, NULL);
	glVertexAttribPointer(1, 4, GL_FLOAT, 0, 24, (void *)8);
	glDrawArrays(GL_TRIANGLES, 0, n);
}

static int picture_x(int k) { return 100 + k * 61; }
static int picture_y(int k) { return 300 + k * 257; }

static void draw(struct target *t, int k)
{
	float v[36];

	glBindFramebuffer(GL_FRAMEBUFFER, t->fbo);
	glViewport(0, 0, W, H);
	glClearColor(1, 0, 1, 1);
	glClear(GL_COLOR_BUFFER_BIT);
	glUseProgram(pattern);
	glUniform1i(glGetUniformLocation(pattern, "k"), k);
	glDrawArrays(GL_TRIANGLES, 0, 3);
	triangles(squares, square_data, ACROSS * DOWN * 6);
	corners(v, picture_x(k), picture_y(k), SIDE, SIDE, NULL, 1);
	glBindBuffer(GL_ARRAY_BUFFER, picture_data);
	glBufferData(GL_ARRAY_BUFFER, sizeof(v), v, GL_STREAM_DRAW);
	glEnable(GL_BLEND);
	triangles(picture, picture_data, 6);
	glDisable(GL_BLEND);
	glFinish();
}

/* how many points are not as they should be; the last one's place and colours */
static int compare(const struct target *t, int k, int *where, uint32_t *is, uint32_t *want)
{
	static uint32_t got[W * H];
	int wrong = 0;

	if (t->memory) {
		struct dma_buf_sync s = { .flags = DMA_BUF_SYNC_START | DMA_BUF_SYNC_READ };

		ioctl(t->fd, DMA_BUF_IOCTL_SYNC, &s);
		for (int y = 0; y < H; y++)
			memcpy(got + y * W, t->memory + (size_t)y * t->line, W * 4);
		s.flags = DMA_BUF_SYNC_END | DMA_BUF_SYNC_READ;
		ioctl(t->fd, DMA_BUF_IOCTL_SYNC, &s);
	} else {
		glReadPixels(0, 0, W, H, GL_RGBA, GL_UNSIGNED_BYTE, got);
	}
	for (int y = 0; y < H; y++) {
		for (int x = 0; x < W; x++) {
			int px = x - picture_x(k), py = y - picture_y(k), n = y / 50 * ACROSS + x / 45, near = 1;
			uint32_t c = got[y * W + x], w = ((x + k * 7) & 255) | ((y + k * 13) & 255) << 8 | ((x * 3 + y * 5 + k) & 255) << 16;

			if (t->memory)	/* there blue comes first */
				c = (c >> 16 & 255) | (c & 0xff00) | (c & 255) << 16;
			c &= 0xffffff;
			if (x % 45 >= 10 && x % 45 < 35 && y % 50 >= 10 && y % 50 < 35)
				w = hash(n);
			if (px >= 0 && px < SIDE && py >= 0 && py < SIDE) {
				uint32_t over = texel(px, py), both = 0;

				for (int s = 0; s < 24; s += 8)
					both |= ((over >> s & 255) + (w >> s & 255) + 1) / 2 << s;
				w = both;
				near = 2;
			}
			for (int s = 0; s < 24 && c != w; s += 8) {
				if (abs((int)(c >> s & 255) - (int)(w >> s & 255)) > near) {
					wrong++;
					*where = y * W + x;
					*is = c;
					*want = w;
					break;
				}
			}
		}
	}
	return wrong;
}

static void test(int screen)
{
	double drawing = 0, begun = now_ms();

	make_things();
	for (int i = 0; i < TARGETS; i++)
		make_target(&targets[i], screen);
	for (int k = 0; k < PICTURES; k++) {
		struct target *t = &targets[k % TARGETS];
		uint32_t is = 0, want = 0;
		double from = now_ms();
		int where = 0, wrong;

		draw(t, k);
		drawing += now_ms() - from;
		glBindFramebuffer(GL_FRAMEBUFFER, t->fbo);
		wrong = compare(t, k, &where, &is, &want);
		if (wrong) {
			printf("STOP: picture %d has %d wrong points, the last at %d,%d: %06x and not %06x\n", k + 1, wrong, where % W, where / W, is, want);
			exit(1);
		}
	}
	if (glGetError())
		stop("something it does not know");
	printf("%s: %d pictures right, %.1f ms each, %.0f ms in all\n", renderer, PICTURES, drawing / PICTURES, now_ms() - begun);
}

static void speed(double seconds)
{
	float v[36];

	make_things();
	for (int i = 0; i < TARGETS; i++)
		make_target(&targets[i], 0);
	corners(v, 0, 0, W, H, NULL, 1);
	glBindBuffer(GL_ARRAY_BUFFER, picture_data);
	glBufferData(GL_ARRAY_BUFFER, sizeof(v), v, GL_STATIC_DRAW);
	printf("%s\n", renderer);
	glEnable(GL_BLEND);
	for (int layers = 1; layers <= 4; layers++) {
		double from = 0, took = 0;
		int n = -TARGETS;	/* the first ones take longer: programs are built, memory is found */

		while (n < 1 || took < seconds * 1e3) {
			if (!n)
				from = now_ms();
			glBindFramebuffer(GL_FRAMEBUFFER, targets[(n + TARGETS) % TARGETS].fbo);
			glViewport(0, 0, W, H);
			glClear(GL_COLOR_BUFFER_BIT);
			for (int i = 0; i < layers; i++)
				triangles(picture, picture_data, 6);
			glFinish();
			if (n++ >= 0)
				took = now_ms() - from;
		}
		printf("%d layer%s over the whole picture: %.0f a second, %.1f ms each\n", layers, layers > 1 ? "s" : "", n * 1e3 / took, took / n);
	}
}

int main(int argc, char **argv)
{
	const char *what = argc > 1 ? argv[1] : "";
	int screen = !strcmp(what, "screen"), fd;

	setvbuf(stdout, NULL, _IOLBF, 0);
	any = argc > 2 && !strcmp(argv[argc - 1], "any");
	if (!screen && strcmp(what, "chip") && strcmp(what, "speed")) {
		fprintf(stderr, "gpu-test chip | screen | speed [<seconds>] [any]\n");
		return 2;
	}
	fd = screen ? device("card", 0, "exynos") : device("renderD", 128, "panfrost");
	if (fd < 0 && (screen || !any)) {
		printf("STOP: no driver for the %s\n", screen ? "screen" : "graphics chip");
		return 1;
	}
	begin(fd);
	if (!strcmp(what, "speed"))
		speed(argc > 2 && atof(argv[2]) > 0 ? atof(argv[2]) : 2);
	else
		test(screen);
	return 0;
}
