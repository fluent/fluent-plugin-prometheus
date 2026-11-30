require 'spec_helper'
require 'fluent/plugin/in_prometheus'
begin
  require 'async/http'
rescue LoadError
  # async-http is a runtime dependency of fluentd v1.19.0 and later only.
  return
end
require 'fluent/plugin/in_prometheus/async_wrapper'
require 'socket'

describe Fluent::Plugin::PrometheusInput::AsyncWrapper do
  let(:client) { Object.new.extend(described_class) }

  it 'times out before a slow worker responds' do
    stub_const("#{described_class}::AsyncHttpWrapper::REQUEST_TIMEOUT", 0.5)
    server = TCPServer.new('127.0.0.1', 0)
    port = server.addr[1]
    answered = Queue.new
    acceptor = Thread.new do
      socket = server.accept
      begin
        sleep 3
        answered << true
        socket.write("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
      rescue IOError, SystemCallError
      ensure
        socket.close
      end
    end

    expect {
      Sync do
        client.do_request(host: '127.0.0.1', port: port, secure: false) do |http|
          http.get('/metrics')
        end
      end
    }.to raise_error(Async::TimeoutError)
    expect(answered).to be_empty
  ensure
    acceptor&.kill
    acceptor&.join
    server&.close
  end

  # Makes worker.test resolve to the given addresses, in this order.
  def resolve_worker_to(*addresses)
    allow(Addrinfo).to receive(:foreach).and_call_original
    allow(Addrinfo).to receive(:foreach).with('worker.test', any_args) do |*, &block|
      addresses.each(&block)
    end
  end

  it 'keeps the timeout when the first address stalls and the next one answers late' do
    stub_const("#{described_class}::AsyncHttpWrapper::REQUEST_TIMEOUT", 0.5)
    # A listener with a full queue, so that a new connect to it stalls.
    stalled = Socket.new(:INET, :STREAM)
    stalled.bind(Addrinfo.tcp('127.0.0.1', 0))
    stalled.listen(0)
    queued = 3.times.map do
      socket = Socket.new(:INET, :STREAM)
      begin
        socket.connect_nonblock(stalled.local_address)
      rescue IO::WaitWritable
      end
      socket
    end
    late = TCPServer.new('127.0.0.1', 0)
    answered = Queue.new
    acceptor = Thread.new do
      socket = late.accept
      begin
        sleep 3
        answered << true
        socket.write("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
      rescue IOError, SystemCallError
      ensure
        socket.close
      end
    end
    resolve_worker_to(stalled.local_address, Addrinfo.tcp('127.0.0.1', late.addr[1]))

    expect {
      Sync do
        client.do_request(host: 'worker.test', port: 80, secure: false) do |http|
          http.get('/metrics')
        end
      end
    }.to raise_error(Async::TimeoutError)
    expect(answered).to be_empty
  ensure
    acceptor&.kill
    acceptor&.join
    late&.close
    queued&.each(&:close)
    stalled&.close
  end

  it 'connects to the next address when the first one refuses the connection' do
    refused = TCPServer.new('127.0.0.1', 0)
    refused_port = refused.addr[1]
    refused.close
    server = TCPServer.new('127.0.0.1', 0)
    acceptor = Thread.new do
      socket = server.accept
      socket.readpartial(4096)
      socket.write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")
      socket.close
    end
    resolve_worker_to(Addrinfo.tcp('127.0.0.1', refused_port), Addrinfo.tcp('127.0.0.1', server.addr[1]))

    response = Sync do
      client.do_request(host: 'worker.test', port: 80, secure: false) do |http|
        http.get('/metrics')
      end
    end
    expect(response.code).to eq('200')
    expect(response.body).to eq('ok')
  ensure
    acceptor&.kill
    acceptor&.join
    server&.close
  end
end
