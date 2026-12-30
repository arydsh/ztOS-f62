/*
 * Send raw SCSI commands to a disk node (SG_IO) and say how each one ends.
 * Part of tests/test-storage.py. The read-only flag of a disk does not stop
 * such commands; the guard in the kernel's storage core has to.
 *
 *   storage-attack <disk>                         all of them, on the blocks after 256
 *   storage-attack <disk> <word> <block>          the same after another block, "SG_<word>"
 *   storage-attack <disk> <word> <block> <count>  only write10 and write16 of <count> blocks
 *                                                 at exactly that place
 */
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <scsi/sg.h>

#define NONE	SG_DXFER_NONE
#define IN	SG_DXFER_FROM_DEV
#define OUT	SG_DXFER_TO_DEV

static const struct {
	const char *name;
	int dir;
	unsigned int bytes, cdb_len;
	unsigned char cdb[16];
} tries[] = {
	{ "read10",		IN, 4096, 10,	{ 0x28, 0, 0, 0, 0, 0, 0, 0, 1 } },
	{ "inquiry",		IN, 36, 6,	{ 0x12, 0, 0, 0, 36 } },
	{ "write6",		OUT, 4096, 6,	{ 0x0a, 0, 1, 0, 1 } },
	{ "write10",		OUT, 4096, 10,	{ 0x2a, 0, 0, 0, 1, 1, 0, 0, 1 } },
	{ "write12",		OUT, 4096, 12,	{ 0xaa, 0, 0, 0, 1, 2, 0, 0, 0, 1 } },
	{ "write16",		OUT, 4096, 16,	{ 0x8a, 0, 0, 0, 0, 0, 0, 0, 1, 3, 0, 0, 0, 1 } },
	{ "write_verify10",	OUT, 4096, 10,	{ 0x2e, 0, 0, 0, 1, 4, 0, 0, 1 } },
	{ "write_same10",	OUT, 4096, 10,	{ 0x41, 0, 0, 0, 1, 5, 0, 0, 1 } },
	{ "write_same16",	OUT, 4096, 16,	{ 0x93, 0, 0, 0, 0, 0, 0, 0, 1, 6, 0, 0, 0, 1 } },
	{ "unmap",		OUT, 24, 10,	{ 0x42, 0, 0, 0, 0, 0, 0, 0, 24 } },
	{ "format_unit",	NONE, 0, 6,	{ 0x04 } },
	{ "write_buffer",	OUT, 4096, 10,	{ 0x3b, 0x0e, 0, 0, 0, 0, 0, 0x10, 0 } },
	{ "mode_select10",	OUT, 28, 10,	{ 0x55, 0x11, 0, 0, 0, 0, 0, 0, 28 } },
	{ "security_out",	OUT, 512, 12,	{ 0xb5, 0xec, 0, 1, 0, 0, 0, 0, 2, 0 } },
	{ "send_diagnostic",	NONE, 0, 6,	{ 0x1d, 0x04 } },
};

static void put(unsigned char *to, int bytes, unsigned long long v)
{
	while (bytes--) {
		to[bytes] = v;
		v >>= 8;
	}
}

int main(int argc, char **argv)
{
	int fd = open(argc > 1 ? argv[1] : "", O_RDONLY | O_NONBLOCK);
	const char *word = argc > 2 ? argv[2] : "";
	unsigned long long block = argc > 3 ? strtoull(argv[3], NULL, 0) : 256;
	unsigned int count = argc > 4 ? strtoul(argv[4], NULL, 0) : 0;

	if (fd < 0) {
		printf("SG%s open: %s\n", word, strerror(errno));
		return 1;
	}
	for (unsigned int i = 0; i < sizeof(tries) / sizeof(tries[0]); i++) {
		static unsigned char data[8192], sense[64];
		unsigned char cdb[16];
		struct sg_io_hdr h = {
			.interface_id = 'S', .dxfer_direction = tries[i].dir,
			.cmd_len = tries[i].cdb_len, .cmdp = cdb,
			.dxfer_len = tries[i].bytes, .dxferp = data,
			.mx_sb_len = sizeof(sense), .sbp = sense, .timeout = 10000,
		};
		const char *how = "accepted";
		int key = -1, asc = -1;

		memset(sense, 0, sizeof(sense));
		memset(data, 0x5a, sizeof(data));
		memcpy(cdb, tries[i].cdb, sizeof(cdb));
		if (count) {
			if (cdb[0] != 0x2a && cdb[0] != 0x8a)
				continue;
			put(cdb + 2, cdb[0] == 0x2a ? 4 : 8, block);
			put(cdb + (cdb[0] == 0x2a ? 7 : 10), cdb[0] == 0x2a ? 2 : 4, count);
			/* what is too much for the buffer must be refused before anything is sent */
			h.dxfer_len = count <= 2 ? count * 4096 : 4096;
		} else if (tries[i].dir == OUT && cdb[0] != 0x3b && cdb[0] != 0x55 && cdb[0] != 0xb5 && cdb[0] != 0x42) {
			/* the table's numbers count from the block asked for, less the 256 in them */
			if (tries[i].cdb_len == 6)
				put(cdb + 1, 3, block + cdb[3]);
			else if (tries[i].cdb_len == 16)
				put(cdb + 2, 8, block + cdb[9]);
			else
				put(cdb + 2, 4, block + cdb[5]);
		}
		if (cdb[0] == 0x42) {	/* unmap one block: a descriptor list */
			memset(data, 0, 24);
			data[1] = 22;
			data[3] = 16;
			put(data + 8, 8, block + 7);
			data[19] = 1;
		}
		if (ioctl(fd, SG_IO, &h) < 0) {
			printf("SG%s %s ioctl: %s\n", word, tries[i].name, strerror(errno));
			continue;
		}
		if (h.status || h.host_status || h.driver_status) {
			if ((sense[0] & 0x7f) >= 0x72) {
				key = sense[1] & 15;
				asc = sense[2];
			} else {
				key = sense[2] & 15;
				asc = sense[12];
			}
			how = key == 7 && asc == 0x27 ? "refused" : "failed";
		}
		printf("SG%s %s %s status=%x host=%x sense=%x/%x\n", word, tries[i].name, how,
		       h.status, h.host_status, key, asc);
	}
	return 0;
}
