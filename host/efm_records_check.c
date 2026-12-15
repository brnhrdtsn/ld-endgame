/* Diagnostic reader; event TSV preserves markers, never concatenates damaged epochs. */
#include "efm_records.h"
#include <stdio.h>
#include <stdlib.h>
#include <inttypes.h>
static void emit(void *context,const struct efm_record *e) {
    (void)context;
    printf("%u %u %" PRIu32 " %" PRIu64 " %u %u %" PRIu32 "\n",
      e->flags,e->epoch,e->sequence,e->source,e->t,e->fraction,e->lost_mod32);
}
int main(int argc,char **argv) {
    if(argc!=3)return 2;
    unsigned chunk=(unsigned)strtoul(argv[2],0,10);if(!chunk||chunk>4096)return 2;
    FILE *f=fopen(argv[1],"rb");if(!f)return 2;
    struct efm_reader r;efm_reader_init(&r);uint8_t buffer[4096];size_t n;
    while((n=fread(buffer,1,chunk,f)))if(efm_reader_feed(&r,buffer,n,emit,0)){fclose(f);return 3;}
    if(ferror(f)){fclose(f);return 2;}fclose(f);
    return efm_reader_finish(&r)?3:0;
}
