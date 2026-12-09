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

	match req.url {
		'/' {
			res.status_code = 200
			res.body = 'dsearch - From V'
		}
		else {
			res.status_code = 404
			res.body = 'Your lost\n'
		}
	}
	return res
}

fn get_local_ip() !string {
	mut conn := net.dial_udp('8.8.8.8:80')!
	defer {
		conn.close() or {}
	}
	addr := net.addr_from_socket_handle(conn.sock.handle)
	return addr.str().all_before_last(':')
}

pub fn start_server() {
	mut s := Server{
		addr:    ':${port}'
		handler: ServerHandler{}
	}
	s.listen_and_serve()
}

pub fn get_server_addr() !string {
	ip := get_local_ip()!
	return 'http://${ip}:${port}'
}
