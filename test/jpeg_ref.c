/*
 * Reference side of src/image/jpeg_test.zig: the IJG JPEG library 6
 * (code/jpeg-6, no longer built into the game) driven the way the
 * renderer's LoadJPG / SaveJPG did, plus a more flexible encoder to make
 * test inputs (sampling factors, grayscale, restart intervals).
 *
 * Replaces jerror.c and jmemnobs.c, which include the renderer's
 * tr_local.h: errors longjmp back to the caller, memory is malloc.
 */
#include <setjmp.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define JPEG_INTERNALS
#include "jinclude.h"
#include "jpeglib.h"
#include "jmemsys.h"

/* ---- jmemnobs.c ---- */
GLOBAL void *jpeg_get_small(j_common_ptr cinfo, size_t n) { return malloc(n); }
GLOBAL void jpeg_free_small(j_common_ptr cinfo, void *p, size_t n) { free(p); }
GLOBAL void *jpeg_get_large(j_common_ptr cinfo, size_t n) { return malloc(n); }
GLOBAL void jpeg_free_large(j_common_ptr cinfo, void *p, size_t n) { free(p); }
GLOBAL long jpeg_mem_available(j_common_ptr cinfo, long min, long max, long already) { return max; }
GLOBAL void jpeg_open_backing_store(j_common_ptr cinfo, backing_store_ptr info, long total)
{
	ERREXIT(cinfo, JERR_NO_BACKING_STORE);
}
GLOBAL long jpeg_mem_init(j_common_ptr cinfo) { return 0; }
GLOBAL void jpeg_mem_term(j_common_ptr cinfo) {}

/* ---- jerror.c ---- */
struct ref_err {
	struct jpeg_error_mgr pub;
	jmp_buf jb;
};

static void error_exit(j_common_ptr cinfo)
{
	longjmp(((struct ref_err *)cinfo->err)->jb, 1);
}
static void emit_message(j_common_ptr cinfo, int level)
{
	if (level < 0) cinfo->err->num_warnings++;
}
static void output_message(j_common_ptr cinfo) {}
static void format_message(j_common_ptr cinfo, char *buf)
{
	sprintf(buf, "jpeg-6 message %d", cinfo->err->msg_code);
}
static void reset_error_mgr(j_common_ptr cinfo)
{
	cinfo->err->num_warnings = 0;
	cinfo->err->msg_code = 0;
}

GLOBAL struct jpeg_error_mgr *jpeg_std_error(struct jpeg_error_mgr *err)
{
	memset(err, 0, sizeof(*err));
	err->error_exit = error_exit;
	err->emit_message = emit_message;
	err->output_message = output_message;
	err->format_message = format_message;
	err->reset_error_mgr = reset_error_mgr;
	return err;
}

/*
 * LoadJPG's decode (tr_image.c): RGBA, grayscale expanded, alpha 255.
 * `data` must be readable well past its end: jdatasrc.c reads 4 KiB at a
 * time without a length.  Stops after the last scanline rather than
 * reading on to EOI.  Returns malloc'd pixels, or NULL with *code set to
 * jpeg-6's message code.
 */
unsigned char *ref_decode(const unsigned char *data, int *width, int *height, int *code)
{
	struct jpeg_decompress_struct cinfo;
	struct ref_err jerr;
	unsigned char *volatile out = NULL;
	unsigned w, h, stride, i, n;

	memset(&cinfo, 0, sizeof(cinfo));
	cinfo.err = jpeg_std_error(&jerr.pub);
	if (setjmp(jerr.jb)) {
		*code = jerr.pub.msg_code;
		jpeg_destroy_decompress(&cinfo);
		free(out);
		return NULL;
	}
	jpeg_create_decompress(&cinfo);
	jpeg_stdio_src(&cinfo, (unsigned char *)data);
	jpeg_read_header(&cinfo, TRUE);
	jpeg_start_decompress(&cinfo);
	w = cinfo.output_width;
	h = cinfo.output_height;
	n = w * h;
	out = malloc(n * 4);
	stride = w * cinfo.output_components;
	while (cinfo.output_scanline < h) {
		JSAMPROW row = out + stride * cinfo.output_scanline;
		jpeg_read_scanlines(&cinfo, &row, 1);
	}
	if (cinfo.output_components == 1) {
		for (i = n; i-- > 0;) {
			unsigned char g = out[i];
			out[i * 4] = out[i * 4 + 1] = out[i * 4 + 2] = g;
			out[i * 4 + 3] = 255;
		}
	} else {
		for (i = 3; i < n * 4; i += 4) out[i] = 255;
	}
	jpeg_destroy_decompress(&cinfo);
	*width = w;
	*height = h;
	*code = 0;
	return out;
}

/* ---- memory destination; on overflow keeps counting ---- */
struct ref_dest {
	struct jpeg_destination_mgr pub;
	unsigned char *buf;
	size_t size, spilled;
	unsigned char scratch[4096];
};

static void init_destination(j_compress_ptr cinfo)
{
	struct ref_dest *d = (struct ref_dest *)cinfo->dest;
	d->pub.next_output_byte = d->buf;
	d->pub.free_in_buffer = d->size;
	d->spilled = 0;
}
static boolean empty_output_buffer(j_compress_ptr cinfo)
{
	struct ref_dest *d = (struct ref_dest *)cinfo->dest;
	d->spilled += (d->pub.next_output_byte == d->buf + d->size) ? d->size : sizeof(d->scratch);
	d->pub.next_output_byte = d->scratch;
	d->pub.free_in_buffer = sizeof(d->scratch);
	return TRUE;
}
static void term_destination(j_compress_ptr cinfo) {}

/*
 * Compresses width * height RGBA pixels (rows bottom up if `bottom_up`).
 * saveJPG: exactly as tr_image.c SaveJPG / SaveJPGToBuffer.  Otherwise
 * `mode` 0 is YCbCr, 1 grayscale (from the red channel), 2 CMYK, 3 YCCK
 * (both Adobe files, RGBA read as CMYK), 4 RGB (Adobe transform 0);
 * `samp`, if not NULL, gives h and v sampling factors for the first three
 * components; `restart` the restart interval in MCUs.  Returns the length, -1 if it did not
 * fit in `size`, or -2 - jpeg-6's message code on error.
 */
int ref_encode(unsigned char *buf, int size, int quality, int width, int height,
               const unsigned char *rgba, int bottom_up, int saveJPG, int mode,
               const int *samp, int restart)
{
	struct jpeg_compress_struct cinfo;
	struct ref_err jerr;
	struct ref_dest dest;
	unsigned char *volatile row = NULL;
	int i, len;

	memset(&cinfo, 0, sizeof(cinfo));
	cinfo.err = jpeg_std_error(&jerr.pub);
	if (setjmp(jerr.jb)) {
		int code = jerr.pub.msg_code;
		jpeg_destroy_compress(&cinfo);
		free(row);
		return -2 - code;
	}
	jpeg_create_compress(&cinfo);
	dest.pub.init_destination = init_destination;
	dest.pub.empty_output_buffer = empty_output_buffer;
	dest.pub.term_destination = term_destination;
	dest.buf = buf;
	dest.size = size;
	cinfo.dest = &dest.pub;
	cinfo.image_width = width;
	cinfo.image_height = height;
	if (saveJPG) mode = 0;
	cinfo.input_components = mode == 1 ? 1 : 4;
	cinfo.in_color_space = mode == 1 ? JCS_GRAYSCALE : mode == 2 || mode == 3 ? JCS_CMYK : JCS_RGB;
	jpeg_set_defaults(&cinfo);
	if (mode == 3) jpeg_set_colorspace(&cinfo, JCS_YCCK);
	if (mode == 4) jpeg_set_colorspace(&cinfo, JCS_RGB);
	jpeg_set_quality(&cinfo, quality, TRUE);
	if (saveJPG) {
		if (quality >= 85) {
			cinfo.comp_info[0].h_samp_factor = 1;
			cinfo.comp_info[0].v_samp_factor = 1;
		}
	} else {
		if (samp)
			for (i = 0; i < cinfo.num_components && i < 3; i++) {
				cinfo.comp_info[i].h_samp_factor = samp[2 * i];
				cinfo.comp_info[i].v_samp_factor = samp[2 * i + 1];
			}
		cinfo.restart_interval = restart;
	}
	jpeg_start_compress(&cinfo, TRUE);
	row = malloc(width * 4);
	while (cinfo.next_scanline < cinfo.image_height) {
		unsigned y = cinfo.next_scanline;
		const unsigned char *src = rgba + (size_t)(bottom_up ? height - 1 - y : y) * width * 4;
		JSAMPROW r = row;
		if (cinfo.input_components == 1)
			for (i = 0; i < width; i++) row[i] = src[i * 4];
		else
			memcpy(row, src, width * 4);
		jpeg_write_scanlines(&cinfo, &r, 1);
	}
	jpeg_finish_compress(&cinfo);
	len = (int)(dest.spilled ? -1 : (int)(dest.pub.next_output_byte - buf));
	jpeg_destroy_compress(&cinfo);
	free(row);
	return len;
}

/* Reads a file into a buffer with 64 KiB of zeros after it. */
unsigned char *ref_load(const char *path, int *len)
{
	FILE *f = fopen(path, "rb");
	unsigned char *buf;
	long n;
	if (!f) return NULL;
	fseek(f, 0, SEEK_END);
	n = ftell(f);
	fseek(f, 0, SEEK_SET);
	buf = calloc(n + 65536, 1);
	if (fread(buf, 1, n, f) != (size_t)n) {
		free(buf);
		buf = NULL;
	}
	fclose(f);
	*len = (int)n;
	return buf;
}
