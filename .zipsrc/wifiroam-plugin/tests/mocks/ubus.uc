/* In-memory ubus stub used only by the offline regression tests. */
export const STATUS_OK = 0;
export const STATUS_INVALID_ARGUMENT = 2;
export const STATUS_NOT_FOUND = 4;
export const STATUS_CONNECTION_FAILED = 4;

let handlers = {}, calls = [], channels = [];

export function reset() { handlers = {}; calls = []; channels = []; }
export function set_handler(obj, method, fn) { handlers[obj + " " + method] = fn; }
export function get_calls() { return calls; }
export function get_channels() { return channels; }
export function clear_calls() { calls = []; }
export function call_count(obj, method) {
	let n = 0, key = obj + " " + method;
	for (let c in calls)
		if (c == key)
			n++;
	return n;
}

export function connect() {
	return {
		call: function(obj, method, args) {
			let key = obj + " " + method;
			push(calls, key);
			let h = handlers[key];
			return (h != null) ? h(args) : null;
		},
		publish: function() {},
		disconnect: function() {}
	};
}

export function open_channel(sock, rx_cb, disc_cb) {
	let ch = { requests: [], defers: [], replies: [], rejects: [], disconnected: false };
	ch.request = function(req) {
		push(ch.requests, req);
		return null;
	};
	ch.defer = function(req) {
		push(ch.defers, req);
		return {
			reply: function(data, code) { push(ch.replies, { data: data, code: code }); },
			reject: function(code, msg) { push(ch.rejects, { code: code, msg: msg }); },
			completed: function() { return false; },
			abort: function() {}
		};
	};
	ch.disconnect = function() {
		ch.disconnected = true;
		if (disc_cb != null)
			disc_cb();
	};
	push(channels, ch);
	return ch;
}
