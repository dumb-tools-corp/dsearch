module server

import net
import net.http { Request, Response, Server }

const port = 4321

struct ServerHandler {}

fn (h ServerHandler) handle(req Request) Response {
	mut res := Response{
		header: http.new_header_from_map({
			.content_type: 'text/plain'
		})
	}
	if req.url == '/' {
		res.status_code = 200
		res.body = 'dsearch - From V'
	} else {
		res.status_code = 404
		res.body = 'Not found\n'
	}
	return res
}

pub fn get_server_addr() !string {
	mut conn := net.dial_udp('8.8.8.8:80')!
	defer {
		conn.close() or {}
	}
	ip := net.addr_from_socket_handle(conn.sock.handle).str().all_before_last(':')
	return 'http://${ip}:${port}'
}

pub fn start_server() {
	if addr := get_server_addr() {
		println('Server started at: ${addr}')
	}
	mut s := Server{
		addr:    ':${port}'
		handler: ServerHandler{}
	}
	s.listen_and_serve()
}
