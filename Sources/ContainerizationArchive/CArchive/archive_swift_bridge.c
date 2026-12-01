/*
 * Copyright © 2025-2026 Apple Inc. and the Containerization project authors.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *   https://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

#include "archive_bridge.h"
#include <zlib.h>

void archive_set_error_wrapper(struct archive *a, int error_number, const char *error_string) {
    archive_set_error(a, error_number, "%s", error_string);
}

int containerization_read_gzip(const char *path, void *context,
                               void (*consume)(void *, const uint8_t *, size_t)) {
    gzFile file = gzopen(path, "rb");
    if (file == NULL) return Z_ERRNO;

    int status = Z_DATA_ERROR;
    // gzread also accepts uncompressed input. OCI declares this layer as gzip.
    if (!gzdirect(file)) {
        uint8_t bytes[32768];
        int count;
        while ((count = gzread(file, bytes, sizeof(bytes))) > 0) {
            consume(context, bytes, (size_t)count);
        }
        // A short final member can report EOF but leave Z_BUF_ERROR set.
        gzerror(file, &status);
    }
    int close_status = gzclose(file);
    return status == Z_OK ? close_status : status;
}
