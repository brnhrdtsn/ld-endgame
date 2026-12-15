"""Sequential streaming playback epochs over TCP on a qualified RFS1 image."""
import argparse
import json
import socket
import time
from host.rf_stream_buffered import receive
from hps.rf_stream_backend import StreamBackend, prepare_epoch
from hps.rf_stream_uio import StreamUIO
from hps.rf_stream_dma import StreamDMA


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    interface = parser.add_mutually_exclusive_group(required=True)
    interface.add_argument('--uio')
    interface.add_argument('--dma')
    parser.add_argument('--library', required=True)
    parser.add_argument('--bind', default='127.0.0.1')
    parser.add_argument('--peer', required=True, help='expected PC IPv4 address')
    parser.add_argument('--port', type=int, default=5821)
    parser.add_argument('--first', type=int, default=39900000)
    parser.add_argument('--timeout', type=float, default=10)
    parser.add_argument('--prefetch-chunks', type=int, choices=range(2,17), default=2,
                        help='bounded RAM chunk slots; independent of the two FPGA banks')
    parser.add_argument('--serve', action='store_true', help='accept successive clips, rearming between connections; DMA only')
    args = parser.parse_args()
    if args.serve and not args.dma:
        parser.error('--serve requires the exclusive DMA interface')
    interface_type = StreamDMA if args.dma else StreamUIO
    with interface_type(args.dma or args.uio, args.library) as io:
        with socket.socket() as server:
            server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            server.bind((args.bind, args.port)); server.listen(1)
            server.settimeout(None if args.serve else 120)
            print(json.dumps(dict(listening=args.bind, port=args.port, identity='RFS1', serve=args.serve)), flush=True)
            run = 0
            while True:
                connection, peer = server.accept()
                with connection:
                    if peer[0] != args.peer:
                        print(json.dumps(dict(rejected_peer=peer[0])), flush=True)
                        continue
                    connection.settimeout(args.timeout)
                    # Previous result is logged before its counters can be cleared.
                    if args.serve:
                        previous = io.read32(4)
                        restarted = prepare_epoch(io)
                        print(json.dumps(dict(restarted=restarted, previous_csr_status=previous)), flush=True)
                    backend = StreamBackend(io, args.first, timeout=args.timeout)
                    start = time.monotonic(); run += 1
                    try:
                        result = receive(connection, backend, args.first, prefetch_chunks=args.prefetch_chunks)
                    except Exception as error:
                        print(json.dumps(dict(run=run, status='FAILED', error=str(error),
                                              csr_status=io.read32(4), metrics=backend.metrics)), flush=True)
                        if not args.serve: raise
                        continue
                    result.update(run=run, seconds=time.monotonic()-start, csr_status=io.read32(4), metrics=backend.metrics)
                    print(json.dumps(result), flush=True)
                if not args.serve: break


if __name__ == '__main__': main()
