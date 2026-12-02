# frozen_string_literal: true

require 'spec_helper'
require 'logger'

# Eventos que cambiaron con ADR-131 (#79): llegan al logger como Hash, completos y con
# los nombres de OpenTelemetry. Y loguear no cambia lo que la gema publica o devuelve.
RSpec.describe 'Eventos de log de bug_bunny' do
  # [severidad, Hash] de cada evento que recibe el logger, sin formatear.
  let(:logged) { [] }

  def capture_logger(entries, level: Logger::DEBUG)
    Logger.new(StringIO.new).tap do |l|
      l.level = level
      l.formatter = lambda do |severity, _time, _prog, msg|
        entries << [severity, msg]
        ''
      end
    end
  end

  def event(name)
    logged.map(&:last).find { |msg| msg.is_a?(Hash) && msg[:event] == name }
  end

  before do
    @prev_logger = BugBunny.configuration.logger
    BugBunny.configuration.logger = capture_logger(logged)
  end

  after { BugBunny.configuration.logger = @prev_logger }

  describe BugBunny::Configuration do
    it 'no tiene logger por defecto (D-01)' do
      expect(described_class.new.logger).to be_nil
    end
  end

  describe BugBunny::Consumer do
    let(:published) { [] }
    let(:default_exchange) do
      ex = double('default_exchange')
      allow(ex).to receive(:publish) { |payload, **opts| published << [payload, opts] }
      ex
    end
    let(:channel) do
      ch = double('channel', reject: nil, ack: nil, open?: true)
      allow(ch).to receive(:default_exchange).and_return(default_exchange)
      ch
    end
    let(:session) do
      s = instance_double(BugBunny::Session)
      allow(s).to receive(:channel).and_return(channel)
      allow(s).to receive(:close)
      s
    end
    let(:consumer) do
      c = described_class.new(BunnyMocks::FakeConnection.new(true, BunnyMocks::FakeChannel.new(true)))
      c.instance_variable_set(:@session, session)
      c
    end
    let(:delivery_info) do
      double('delivery_info', exchange: 'x', routing_key: 'users.show', delivery_tag: 'tag-1', redelivered?: false)
    end
    let(:properties) do
      double('properties', type: 'users/show', headers: { 'x-http-method' => 'GET' },
                           correlation_id: 'cid-1', reply_to: 'amq.rabbitmq.reply-to',
                           content_type: 'application/json')
    end
    let(:controller_class) do
      Class.new(BugBunny::Controller) do
        def show
          render status: 200, json: { 'k' => 'v' * 600 }
        end
      end
    end

    before do
      allow(BugBunny.routes).to receive(:recognize)
        .and_return({ controller: 'users', action: 'show', params: {}, namespace: nil })
      stub_const('BugBunny::Controllers::UsersController', controller_class)
    end

    describe 'consumer.message_received_body' do
      let(:body) { "{\"a\":\"#{'x' * 600}\"}" }

      it 'lleva el body completo como request_body (E-01)' do
        consumer.send(:process_message, delivery_info, properties, body)

        expect(event('consumer.message_received_body')).to include(request_body: body, body_size: 608)
      end

      it 'no usa la clave body, que en exis_ray es el cuerpo del log (E-02)' do
        consumer.send(:process_message, delivery_info, properties, body)

        expect(event('consumer.message_received_body')).not_to have_key(:body)
      end
    end

    describe 'consumer.rpc_reply' do
      let(:payload) { { status: 200, body: { 'k' => 'v' * 600 } } }

      it 'publica exactamente el JSON de la respuesta: loguear el objeto no lo altera (G-01)' do
        consumer.send(:reply, payload, 'amq.rabbitmq.reply-to', 'cid-1')

        expect(published.map(&:first)).to eq([%({"status":200,"body":{"k":"#{'v' * 600}"}})])
      end

      it 'loguea response_body como objeto completo, con su tamaño (G-02)' do
        consumer.send(:reply, payload, 'amq.rabbitmq.reply-to', 'cid-1')

        expect(event('consumer.rpc_reply')).to include(response_body: { 'k' => 'v' * 600 },
                                                       response_body_size: 608)
      end
    end

    describe 'cuando el procesamiento levanta' do
      let(:error) do
        RuntimeError.new('boom').tap { |e| e.set_backtrace(%w[a:1 b:2 c:3 d:4 e:5 f:6 g:7]) }
      end

      before do
        allow(controller_class).to receive(:call).and_raise(error)
        allow(consumer).to receive(:handle_fatal_error)
      end

      it 'loguea el stacktrace entero con su nombre de OpenTelemetry (F-01)' do
        consumer.send(:process_message, delivery_info, properties, '{}')

        expect(event('consumer.execution_error_backtrace'))
          .to include('exception.stacktrace': "a:1\nb:2\nc:3\nd:4\ne:5\nf:6\ng:7")
        expect(event('consumer.execution_error_backtrace')).not_to have_key(:backtrace)
        expect(event('consumer.execution_error')).to include('exception.type': 'RuntimeError',
                                                             'exception.message': 'boom')
      end

      it 'sigue respondiendo el error y rechazando el mensaje (F-02)' do
        consumer.send(:process_message, delivery_info, properties, '{}')

        expect(consumer).to have_received(:handle_fatal_error).with(properties, 500, 'Internal Server Error',
                                                                    'boom', error)
        expect(channel).to have_received(:reject).with('tag-1', false)
      end
    end

    describe 'sin logger (el default)' do
      before { BugBunny.configuration.logger = nil }

      it 'procesa, responde y confirma el mensaje igual (D-02)' do
        expect { consumer.send(:process_message, delivery_info, properties, '{}') }.not_to raise_error

        expect(published.size).to eq(1)
        expect(JSON.parse(published.first.first)).to include('status' => 200)
        expect(channel).to have_received(:ack).with('tag-1')
        expect(channel).not_to have_received(:reject)
      end
    end
  end

  describe BugBunny::Controller do
    let(:error) { RuntimeError.new('boom').tap { |e| e.set_backtrace(%w[a:1 b:2 c:3 d:4 e:5 f:6 g:7]) } }
    let(:raising) do
      err = error
      Class.new(BugBunny::Controller) { define_method(:index) { raise err } }
    end

    def call(klass)
      klass.call(headers: { action: 'index' }, body: {})
    end

    it 'responde 500 con el detalle del error, igual que antes (H-01)' do
      response = call(raising)

      expect(response[:status]).to eq(500)
      expect(response[:body]).to include(detail: 'boom', type: 'RuntimeError')
      expect(response[:body][:bug_bunny_exception]).not_to be_nil
    end

    it 'loguea controller.unhandled_exception en :error con los nombres de OpenTelemetry (H-02)' do
      call(raising)

      severity, msg = logged.find { |_, m| m[:event] == 'controller.unhandled_exception' }
      expect(severity).to eq('ERROR')
      expect(msg).to include('exception.type': 'RuntimeError', 'exception.message': 'boom',
                             'exception.stacktrace': "a:1\nb:2\nc:3\nd:4\ne:5\nf:6\ng:7")
      expect(msg).not_to include(:backtrace, :error_class, :error_message)
    end

    it 'no loguea unhandled_exception si un rescue_from la maneja (H-03)' do
      handled = Class.new(raising) do
        rescue_from(RuntimeError) { |_e| render status: 422, json: { error: 'x' } }
      end

      expect(call(handled)[:status]).to eq(422)
      expect(event('controller.unhandled_exception')).to be_nil
    end
  end

  describe BugBunny::Producer do
    let(:producer) { described_class.new(instance_double(BugBunny::Session)) }
    let(:request) do
      instance_double(BugBunny::Request, method: :get, path: 'users/1', final_routing_key: 'users',
                                         correlation_id: 'cid-1', exchange: 'x', exchange_type: 'direct',
                                         exchange_options: nil, body: 'b' * 700)
    end

    it 'producer.rpc_response_received lleva el body y los headers completos, como objetos (I-01)' do
      result = { body: 'x' * 600, headers: { 'x-a' => '1' } }
      producer.send(:log_rpc_response_received, request, 'cid-1', result, producer.send(:monotonic_now))

      expect(event('producer.rpc_response_received')).to include(response_body: 'x' * 600,
                                                                 response_headers: { 'x-a' => '1' })
    end

    it 'producer.publish_payload lleva el payload completo (J-01)' do
      payload = 'p' * 700
      allow(BugBunny::OTel).to receive(:messaging_headers).and_return({})
      producer.send(:log_request, request, payload)

      expect(event('producer.publish_payload')).to include(payload: payload, body_size: 700)
    end
  end
end
