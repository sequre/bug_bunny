# frozen_string_literal: true

module BugBunny
  # @api private
  module Observability
    private

    # Registra un evento estructurado. Nunca eleva excepciones.
    #
    # Le pasa al logger un `Hash` con los valores completos, como objetos: tapar lo
    # sensible y limitar el tamaño es del logger del servicio (`exis_ray`, ADR-131).
    # El bloque hace que el Hash se arme sólo si el nivel está habilitado.
    #
    # @param level    [Symbol]       Nivel de log (:debug, :info, :warn, :error)
    # @param event    [String]       Nombre del evento en formato "clase.evento"
    # @param metadata [Hash]         Pares clave-valor adicionales
    # @return [void]
    def safe_log(level, event, metadata = {})
      return unless @logger

      @logger.send(level) { { component: observability_name, event: event }.merge(metadata).compact }
    rescue StandardError
      nil
    end

    # Genera los campos de una excepción con los nombres de OpenTelemetry.
    #
    # @param error [Exception] El objeto de error capturado.
    # @return [Hash] `exception.type` y el `exception.message` completo.
    def exception_metadata(error)
      { 'exception.type': error.class.name, 'exception.message': error.message }
    end

    # Timestamp del reloj monotónico para calcular duraciones.
    #
    # @return [Float] Tiempo actual del reloj monotónico.
    def monotonic_now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    # Duración en segundos desde un tiempo de inicio.
    #
    # @param start [Float] Valor devuelto por monotonic_now
    # @return [Float] Duración en segundos redondeada a 6 decimales.
    def duration_s(start)
      (monotonic_now - start).round(6)
    end

    # Infiere el nombre del componente desde el namespace de la clase.
    # Ejemplo: BugBunny::Consumer → "bug_bunny"
    #
    # @return [String] Nombre del componente en snake_case.
    def observability_name
      klass = is_a?(Class) ? self : self.class
      klass.name.split('::').first.gsub(/([a-z\d])([A-Z])/, '\1_\2').downcase
    rescue StandardError
      'unknown'
    end
  end
end
