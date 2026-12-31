# frozen_string_literal: true

# SPDX-License-Identifier: MIT

require "openssl"
require "socket"

# An HTTP server on 127.0.0.1 that keeps the raw request line and headers of
# every request. The block gets each request and its socket, and returns the
# raw response, or nil when it wrote to the socket itself. One connection is
# served at a time, then closed.
class LoopbackServer
  Request = Struct.new(:line, :headers, keyword_init: true) do
    # The request target as sent, query included.
    def target
      line.split(" ".b)[1].to_s
    end
  end

  # The certificate every "https" server presents. Its key never leaves the
  # process, and only the examples that mix in `Examples` trust it.
  KEY = OpenSSL::PKey::EC.generate("prime256v1")
  CERTIFICATE = OpenSSL::X509::Certificate.new.tap do |cert|
    cert.version = 2
    cert.serial = 1
    cert.subject = cert.issuer = OpenSSL::X509::Name.new([["CN", "127.0.0.1"]])
    cert.not_before = Time.now - 3600
    cert.not_after = Time.now + 3600
    cert.public_key = KEY
    extensions = OpenSSL::X509::ExtensionFactory.new(cert, cert)
    cert.add_extension(extensions.create_extension("basicConstraints", "CA:TRUE", true))
    cert.add_extension(extensions.create_extension("subjectAltName", "IP:127.0.0.1"))
    cert.sign(KEY, OpenSSL::Digest.new("SHA256"))
  end

  # Mixed into an example group that talks to these servers.
  module Examples
    # Runs the block with the servers reachable and their certificate
    # trusted, then closes them.
    def with_loopback_servers(*servers)
      store = OpenSSL::X509::Store.new.add_cert(CERTIFICATE)
      allow(Net::HTTP).to receive(:new).and_wrap_original do |original, *args|
        original.call(*args).tap { |http| http.cert_store = store }
      end
      WebMock.disable_net_connect!(allow_localhost: true)
      yield
    ensure
      servers.each(&:close)
      WebMock.disable_net_connect!(allow_localhost: false)
    end
  end

  # A response framed by its Content-Length. `headers` may not set the two
  # headers the server owns.
  def self.response(status, headers = {}, body = "")
    lines = ["HTTP/1.1 #{status} Loopback"]
    headers.each do |name, value|
      lines << "#{name}: #{value}" unless %w[content-length connection].include?(name.downcase)
    end
    # A 1xx, 204 or 304 carries no body (RFC 9110 section 6.4.1).
    framed = status >= 200 && ![204, 304].include?(status)
    lines << "Content-Length: #{body.bytesize}" if framed
    "#{lines.join("\r\n")}\r\nConnection: close\r\n\r\n".b + (framed ? body.b : "")
  end

  attr_reader :requests, :scheme

  def initialize(scheme = "http", &answer)
    raise ArgumentError, "unsupported scheme #{scheme.inspect}" unless %w[http https].include?(scheme)

    @scheme = scheme
    @answer = answer
    @requests = []
    @tcp = TCPServer.new("127.0.0.1", 0)
    @listener = scheme == "https" ? tls(@tcp) : @tcp
    @thread = Thread.new { loop { serve_next } }
    @thread.report_on_exception = false
  end

  def authority
    "127.0.0.1:#{@tcp.addr[1]}"
  end

  def url
    "#{scheme}://#{authority}"
  end

  def close
    @thread.kill
    @thread.join
    @tcp.close
  end

  private

  def tls(tcp)
    context = OpenSSL::SSL::SSLContext.new
    context.cert = CERTIFICATE
    context.key = KEY
    OpenSSL::SSL::SSLServer.new(tcp, context)
  end

  def serve_next
    socket = @listener.accept
    line = socket.gets("\r\n")
    return if line.nil?

    request = Request.new(line: line.b, headers: read_headers(socket))
    @requests << request
    response = @answer.call(request, socket)
    socket.write(response) if response
  rescue SystemCallError, OpenSSL::SSL::SSLError
    # The client left, or refused the certificate: its own result says so.
    nil
  ensure
    socket&.close
  end

  # Request headers as received, names lower-cased.
  def read_headers(socket)
    headers = {}
    while (header = socket.gets("\r\n")) && header != "\r\n"
      name, value = header.delete_suffix("\r\n").split(":", 2)
      headers[name.strip.downcase] = value.to_s.strip
    end
    headers
  end
end
