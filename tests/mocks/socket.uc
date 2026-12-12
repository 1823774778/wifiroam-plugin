/* Stub socket module used only by the offline regression tests. */
export const AF_INET = 2;
export const AF_INET6 = 10;
export const SOCK_DGRAM = 2;
export const SOCK_STREAM = 1;
export const SOL_SOCKET = 1;
export const SO_BROADCAST = 6;
export const SO_REUSEADDR = 2;
export const INADDR_ANY = "0.0.0.0";

export function reset() {}
export function create() { return null; }
export function sockaddr() { return null; }
export function connect() { return null; }
export function listen() { return null; }
export function recvfrom() { return null; }
export function sendto() { return true; }
