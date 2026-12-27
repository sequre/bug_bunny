# frozen_string_literal: true

require 'spec_helper'
require 'support/integration_helper'

module ReplyListenerSpec
  class PingController < BugBunny::Controller
    def index
      render status: :ok, json: { pong: true }
    end
  end
end

RSpec.describe 'Respuestas RPC cuando cambia el canal', :integration do
  let(:queue)      { unique('reply_q') }
  let(:exchange)   { unique('reply_x') }
  let(:connection) { BugBunny.create_connection(network_recovery_interval: 0.2) }
  let(:client)     { BugBunny::Client.new(pool: ConnectionPool.new(size: 1) { connection }) }

  before { BugBunny.configure { |c| c.controller_namespace = 'ReplyListenerSpec' } }

  after do
    BugBunny.configure { |c| c.controller_namespace = 'BugBunny::Controllers' }
    connection.close
  end

  def ping(exchange_name = exchange)
    client.request('ping', method: :get, exchange: exchange_name, exchange_type: 'topic',
                           routing_key: 'ping', timeout: 2)
  end

  def session_channel
    connection.instance_variable_get(:@_bug_bunny_session).channel
  end

  it 'el RPC siguiente a un error de canal recibe su respuesta (#81)' do
    other = BugBunny.create_connection
    mismatched = unique('reply_mismatched_x')
    other.create_channel.fanout(mismatched, BugBunny.configuration.exchange_options)

    with_running_worker(queue: queue, exchange: exchange, routing_key: 'ping') do
      expect(ping['status']).to eq(200)
      expect { ping(mismatched) }.to raise_error(BugBunny::CommunicationError, /PRECONDITION_FAILED/)

      expect(ping['status']).to eq(200)
      expect(session_channel.consumers.size).to eq(1)
    end
  ensure
    other&.create_channel&.exchange_delete(mismatched)
    other&.close
  end

  it 'tras la reconexión de Bunny responde y no suscribe un segundo consumidor' do
    with_running_worker(queue: queue, exchange: exchange, routing_key: 'ping') do
      expect(ping['status']).to eq(200)
      channel = session_channel
      recovered = Concurrent::Event.new
      connection.after_recovery_completed { recovered.set }

      connection.transport.socket.shutdown
      expect(recovered.wait(10)).to be(true)

      expect(ping['status']).to eq(200)
      expect(session_channel).to be(channel)
      expect(channel.consumers.size).to eq(1)
    end
  end
end
