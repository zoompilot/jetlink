"""
A pytest plugin (-p tests.windows_sockets) for the comma's client on Windows,
whose Python sockets have no sendmsg: the same bytes, joined and sent at once.
Nor have they MSG_DONTWAIT; a datagram to this machine does not wait anyway.
"""
import asyncio  # noqa: F401  its import looks for sendmsg too, and then asks for more
import socket


def _sendmsg(sock, buffers, ancdata=(), flags=0, address=None):
  assert not ancdata
  data = b''.join(buffers)
  return sock.send(data, flags) if address is None else sock.sendto(data, flags, address)


if not hasattr(socket.socket, 'sendmsg'):
  socket.socket.sendmsg = _sendmsg
  socket.MSG_DONTWAIT = 0
