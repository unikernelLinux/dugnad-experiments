
#define _GNU_SOURCE

#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <errno.h>
#include <stdint.h>

struct transaction {
	uint64_t start;
	uint64_t end;
};

#define LINE_LENGTH 256

int main(int argc, char **argv)
{
	FILE *tsv, *out;
	char *line_buf;
	size_t line_len = LINE_LENGTH;
	uint64_t threads, clients, transactions;
	uint64_t worker, client, t_id, e_id, tsc, tsc_khz;
	struct transaction *transaction;
	char out_name[LINE_LENGTH];
	char *dot;

	line_buf = malloc(LINE_LENGTH);
	if (!line_buf) {
		perror("malloc()");
		exit(-1);
	}

	memset(out_name, 0, LINE_LENGTH);

	if (argc < 5) {
		fprintf(stderr, "Missing required argument.\n");
		fprintf(stderr,
			"Usage:\n\t%s <path_to_tsv> <num_threads> <clients_per_thread> <transactions_per_client>\n",
			argv[0]);
		exit(-EINVAL);
	}

	threads = strtoul(argv[2], NULL, 10);
	clients = strtoul(argv[3], NULL, 10);
	transactions = strtoul(argv[4], NULL, 10);

	struct transaction (*t)[threads][clients][transactions];
	t = malloc(sizeof(*t));
	memset(*t, 0, sizeof(*t));
	if (!t) {
		perror("malloc()");
		exit(-1);
	}

	tsv = fopen(argv[1], "r");
	if (!tsv) {
		perror("fopen()");
		exit(-1);
	}

	// Read and discard the header line
	if (getline(&line_buf, &line_len, tsv) < 0) {
		fprintf(stderr, "Failed to read from %s\n", argv[1]);
		exit(-1);
	}

	while(getline(&line_buf, &line_len, tsv) > 0) {
		sscanf(line_buf, "%lu\t%lu\t%lu\t%lu\t%lu\t%lu", &worker, &client, &t_id, &e_id,
				&tsc, &tsc_khz);
		// Skip CONNECT_START and CONNECT_END events
		if (e_id == 0 || e_id == 1)
			continue;

		transaction = &(*t)[worker][client][t_id];
		if (transaction->start == 0 || tsc < transaction->start)
			transaction->start = tsc;
		if (transaction->end == 0 || tsc > transaction->end)
			transaction->end = tsc;
	}

	fclose(tsv);

	strncpy(out_name, argv[1], LINE_LENGTH);
	dot = strrchr(out_name, '.');
	dot++;
	*dot = 'j';
	dot++;
	*dot = 's';
	dot++;
	*dot = 'o';
	dot++;
	*dot = 'n';

	out = fopen(out_name, "w");
	if (!out) {
		perror("fopen()");
		exit(1);
	}

	fprintf(out, "{\"tsc_khz\": %lu, \"transaction_latencies\": [", tsc_khz);
	for (uint64_t w = 0; w < threads; w++) {
		for (uint64_t c = 0; c < clients; c++) {
			for (uint64_t iter = 0; iter < transactions; iter++) {
				transaction = &(*t)[w][c][iter];
				if (transaction->start >= transaction->end) {
					fprintf(stderr, "Start time >= end time, we are probably missing events.\n");
					continue;
				}
				fprintf(out, "%lu", transaction->end - transaction->start);
				if (iter < transactions - 1 || c < clients - 1 || w < threads - 1)
					fprintf(out, ", ");
			}
		}
	}
	fprintf(out, "]}\n");
	fclose(out);
	free(t);
	return 0;
}
