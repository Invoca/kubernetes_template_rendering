# frozen_string_literal: true

require "json"
require "jsonnet"
require "open3"
require "tempfile"
require_relative "template"

module KubernetesTemplateRendering
  class JsonnetTemplate < Template
    MULTI_FILE_RENDER_KEY = "MULTI_FILE_RENDER"
    MULTI_FILE_RENDER_FILE_NAME_KEY = "MULTI_FILE_RENDER_NAME"

    ENV_ENGINE_VAR = "KTR_JSONNET_ENGINE"
    DEFAULT_ENGINE = "cpp"
    VALID_ENGINES = ["cpp", "go", "auto"].freeze
    FALLBACK_ENGINES = ["go", "auto"].freeze
    GO_JSONNET_VERSION_MARKER = "Go implementation"

    class MultiFileJsonnetRenderError < StandardError; end
    class GoJsonnetUnavailableError < StandardError; end

    class << self
      def validate_engine(engine)
        normalized = engine.to_s
        unless VALID_ENGINES.include?(normalized)
          raise ArgumentError,
                "Invalid jsonnet_engine #{engine.inspect}. Must be one of: #{VALID_ENGINES.join(', ')}"
        end

        normalized
      end

      def resolve_engine(explicit_engine = nil)
        validate_engine(explicit_engine || env_engine_value || DEFAULT_ENGINE)
      end

      def uses_go_jsonnet?(engine)
        FALLBACK_ENGINES.include?(engine)
      end

      def env_engine_value
        value = ENV.fetch(ENV_ENGINE_VAR, nil)
        value unless value.nil? || value.empty?
      end

      def go_jsonnet_available?
        go_jsonnet_detection[:available]
      end

      def go_jsonnet_detection
        @go_jsonnet_detection_cache ||= {}
        cache_key = ENV.fetch("PATH", nil)
        return @go_jsonnet_detection_cache[cache_key] if @go_jsonnet_detection_cache.key?(cache_key)

        @go_jsonnet_detection_cache[cache_key] = detect_go_jsonnet
      end

      def reset_go_jsonnet_detection!
        @go_jsonnet_detection_cache = {}
      end

      private

      def detect_go_jsonnet
        stdout, stderr, status = Open3.capture3("jsonnet", "--version")
        output = [stdout, stderr].reject(&:empty?).join("\n").strip

        if !status.success?
          {
            available: false,
            reason: "`jsonnet --version` exited with status #{status.exitstatus} (#{output.inspect})"
          }
        elsif output.include?(GO_JSONNET_VERSION_MARKER)
          { available: true, version: output }
        else
          {
            available: false,
            reason: "`jsonnet` on PATH is not go-jsonnet (got: #{output.inspect}; expected #{GO_JSONNET_VERSION_MARKER.inspect})"
          }
        end
      rescue Errno::ENOENT, Errno::EACCES => ex
        {
          available: false,
          reason: "no executable `jsonnet` binary found on PATH (#{ex.message})"
        }
      end
    end

    def initialize(template_path, variables, source_repo: nil, variable_overrides: {}, jsonnet_engine: nil)
      super(template_path, variables, source_repo:, variable_overrides:)
      @jsonnet_engine = self.class.validate_engine(jsonnet_engine) unless jsonnet_engine.nil?
    end

    def render(erb_binding: nil, jsonnet_library_path: nil, jsonnet_engine: nil)
      json_doc = render_json_doc_from_template(jsonnet_library_path, jsonnet_engine)
      if multi_file_jsonnet_doc?(json_doc)
        render_multi_file_jsonnet!(json_doc)
      else
        with_auto_generated_yaml_comment(json_doc.to_yaml)
      end
    end

    private

    def render_json_doc_from_template(jsonnet_library_path, jsonnet_engine = nil)
      engine = self.class.resolve_engine(jsonnet_engine.nil? ? @jsonnet_engine : jsonnet_engine)
      case engine
      when "cpp"
        render_with_cpp(jsonnet_library_path)
      when "go"
        ensure_go_jsonnet_available!
        render_with_go(jsonnet_library_path)
      when "auto"
        if self.class.go_jsonnet_available?
          render_with_go(jsonnet_library_path)
        else
          render_with_cpp(jsonnet_library_path)
        end
      end
    end

    def jpaths(jsonnet_library_path)
      if jsonnet_library_path.nil?
        [File.expand_path("../../../vendor-jb", __dir__)]
      else
        Array(jsonnet_library_path)
      end
    end

    def render_with_cpp(jsonnet_library_path)
      vm = Jsonnet::VM.new
      vm.tla_code("vars", variables.to_json)
      jpaths(jsonnet_library_path).each { |path| vm.jpath_add(path) }
      JSON.parse(vm.evaluate_file(template_path))
    end

    def render_with_go(jsonnet_library_path)
      jpath_args = jpaths(jsonnet_library_path).flat_map { |path| ["-J", path] }

      Tempfile.create(["ktr-vars-", ".json"], encoding: Encoding::UTF_8) do |vars_file|
        vars_file.write(variables.to_json)
        vars_file.flush

        cmd = ["jsonnet", "--tla-code-file", "vars=#{vars_file.path}", *jpath_args, "--", template_path]
        stdout, stderr, status = Open3.capture3(*cmd)
        unless status.success?
          message = stderr.empty? ? "go-jsonnet exited with status #{status.exitstatus}" : stderr
          raise Jsonnet::EvaluationError, message
        end

        JSON.parse(stdout.force_encoding(Encoding::UTF_8))
      end
    end

    def ensure_go_jsonnet_available!
      detection = self.class.go_jsonnet_detection
      return if detection[:available]

      raise GoJsonnetUnavailableError,
            "go-jsonnet engine requested, but #{detection[:reason]}. " \
            "Install go-jsonnet or select the C++ engine with --jsonnet-engine=cpp / #{ENV_ENGINE_VAR}=cpp."
    end

    def multi_file_jsonnet_doc?(json_doc)
      json_doc[MULTI_FILE_RENDER_KEY]
    end

    # Multi-File JSONNET Template Structuring:
    # Top Level - Multi File Hash
    # Keys map to Either Hash or Array
    # If Array, the values of the array must be Hashs.
    # Hash can be either a normal Hash or another Multi-File Hash

    def render_multi_file_jsonnet!(json_doc, file_name_to_yaml_hash = {})
      json_doc.delete(MULTI_FILE_RENDER_KEY)
      json_doc.each do |key, value|
        case value
        when Hash
          render_json_doc(value, key, file_name_to_yaml_hash)
        when NilClass
          next
        else
          raise ArgumentError, "must be a Hash or NilClass, was #{value.inspect}"
        end
      end
      file_name_to_yaml_hash
    end

    def render_json_doc(json_doc, default_file_name, file_name_to_yaml_hash)
      if multi_file_jsonnet_doc?(json_doc)
        render_multi_file_jsonnet!(json_doc, file_name_to_yaml_hash)
      else
        file_name = file_name_from_object(json_doc, default: default_file_name)
        file_name_to_yaml_hash["#{file_name}.yaml"] = with_auto_generated_yaml_comment(json_doc.to_yaml)
      end
    end

    def validate_json_doc!(json_doc, context)
      json_doc.is_a?(Hash) or raise MultiFileJsonnetRenderError, context
    end

    def file_name_from_object(object, default: nil)
      if (base_name = object.delete(MULTI_FILE_RENDER_FILE_NAME_KEY))
        base_name
      else
        default
      end
    end
  end
end
