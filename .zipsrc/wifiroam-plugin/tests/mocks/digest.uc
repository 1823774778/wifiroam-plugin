/* Deterministic digest stub used only by the offline regression tests.
 * Not a real hash - just stable 64 hex chars derived from the input. */
function h32(s, seed) {
	let h = seed;
	for (let i = 0; i < length(s); i++)
		h = ((h * 131) + ord(substr(s, i, 1))) & 0xffffffff;
	return h;
}

export function sha256(s) {
	s = "" + s;
	let a = h32(s, 5381), b = h32(reverse(s), 52711);
	let out = "";
	for (let i = 0; i < 8; i++) {
		a = (a * 1103515245 + 12345) & 0xffffffff;
		b = (b * 214013 + 2531011) & 0xffffffff;
		out += sprintf("%08x%08x", a, b);
	}
	return substr(out, 0, 64);
}
export const md5 = sha256;
export const sha1 = sha256;
