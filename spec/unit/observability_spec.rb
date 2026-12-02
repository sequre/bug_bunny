# frozen_string_literal: true

require 'spec_helper'
require 'logger'

# Contrato de ADR-131: la gema le pasa al logger un Hash completo y no tapa ni recorta.
# Tapar y limitar es del logger del servicio (exis_ray >= 1.0).
RSpec.describe BugBunny::Observability do
  # Host mínimo para ejercitar el mixin.
  let(:host_class) do
    Class.new do
      include BugBunny::Observability

      def initialize(logger)
        @logger = logger
      end

      public :safe_log, :exception_metadata
    end
  end

  # Logger espía: guarda lo que recibe del bloque, sin formatear.
  let(:spy_class) do
    Class.new do
      attr_reader :received

      def initialize(enabled: true)
        @enabled = enabled
      end

      %i[debug info warn error].each do |level|
        define_method(level) do |&block|
          return unless @enabled

          @received = block.call
        end
      end
    end
  end

  # Con nombre bajo BugBunny, para que el component se infiera como en la gema.
  before { stub_const('BugBunny::ObservabilityHost', host_class) }

  let(:spy)  { spy_class.new }
  let(:host) { host_class.new(spy) }

  describe '#safe_log' do
    it 'le pasa al logger el Hash literal, sin tapar ni serializar (A-01)' do
      host.safe_log(:info, 'test.event', password: 'p4ss', details: { 'token' => 't0k', 'n' => 1 })

      expect(spy.received).to eq(
        component: 'bug_bunny', event: 'test.event',
        password: 'p4ss', details: { 'token' => 't0k', 'n' => 1 }
      )
    end

    it 'no recorta valores largos' do
      long = 'x' * 2000
      host.safe_log(:info, 'test.event', request_body: long)

      expect(spy.received[:request_body]).to eq(long)
    end

    it 'omite los nil y conserva el tipo de los valores (A-02)' do
      host.safe_log(:info, 'x', reason: nil, status: 200)

      expect(spy.received).not_to have_key(:reason)
      expect(spy.received[:status]).to eq(200)
    end

    it 'pone component y event primero' do
      host.safe_log(:info, 'x', a: 1)

      expect(spy.received.keys.first(2)).to eq(%i[component event])
    end

    it 'no levanta si el logger falla, y devuelve nil (A-03)' do
      failing = Object.new
      def failing.info(*)
        raise 'logger roto'
      end

      result = nil
      expect { result = host_class.new(failing).safe_log(:info, 'x') }.not_to raise_error
      expect(result).to be_nil
    end

    it 'no hace nada sin logger, el default (A-04)' do
      expect(host_class.new(nil).safe_log(:error, 'x', a: 1)).to be_nil
    end

    it 'no arma el Hash si el nivel está apagado (A-05)' do
      quiet = host_class.new(spy_class.new(enabled: false))
      allow(quiet).to receive(:observability_name).and_call_original
      quiet.safe_log(:debug, 'x', a: 1)

      expect(quiet).not_to have_received(:observability_name)
    end

    it 'control de A-05: con el nivel prendido, arma el Hash' do
      allow(host).to receive(:observability_name).and_call_original
      host.safe_log(:debug, 'x', a: 1)

      expect(host).to have_received(:observability_name).once
    end

    it 'con un Logger común sin el formatter de exis_ray, el valor sale en claro (A-06)' do
      io = StringIO.new
      host_class.new(Logger.new(io)).safe_log(:info, 'e', password: 'p4ss')

      expect(io.string).to include('p4ss')
      expect(io.string).not_to include('[FILTERED]')
    end
  end

  describe '#exception_metadata' do
    let(:message) { "a \"quoted\" #{'x' * 300}" }
    let(:error) { RuntimeError.new(message) }

    it 'usa los nombres de OpenTelemetry, con el mensaje completo (B-01)' do
      expect(host.exception_metadata(error)).to eq(
        'exception.type': 'RuntimeError', 'exception.message': message
      )
    end

    it 'no deja los nombres viejos (B-02)' do
      expect(host.exception_metadata(error).keys).not_to include(:error_class, :error_message)
    end
  end

  describe 'API borrada' do
    it 'ya no expone el filtro propio' do
      expect(described_class).not_to respond_to(:sensitive_key?, :redact_value, :redact_structure)
      expect(defined?(described_class::SENSITIVE_KEYS)).to be_nil
    end
  end
end
