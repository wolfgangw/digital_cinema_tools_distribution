# frozen_string_literal: true

require "optparse"

module DcpInspect
  class CLI
    class Options < DcpInspect::Configuration
      APPLICATION_SETTINGS = %i[dump_result logfile logfile_append logfile_autolog overwrite_logfile debug].freeze
      attr_accessor(*APPLICATION_SETTINGS)

      def initialize(**settings)
        super
        @overwrite_logfile = @debug = false
      end

      def self.parse(arguments, program_name: File.basename($PROGRAM_NAME))
        options = new
        build_parser(options, program_name).parse!(arguments)
        options
      rescue OptionParser::ParseError => error
        warn "Options error: #{error.message}"
        raise SystemExit, 1
      end

      def self.from_configuration(configuration)
        new(**ATTRIBUTES.to_h { |key| [key, configuration.public_send(key)] })
      end

      def self.build_parser(options, program_name)
        OptionParser.new do |parser|
          parser.banner = "#{program_name} v#{DcpInspect::VERSION}\nUsage: #{program_name} [options] <path>\n"
          parser.on("--nh", "--no-hash", "No asset hash checks") { options.check_hashes = false }
          parser.on("--np", "--no-png-hash", "Skip hash checks for standalone PNG subtitle assets") { options.skip_png_hashes = true }
          parser.on("--hl", "--hash-limit limit", String, "Limit asset hash checks to assets smaller than limit") do |limit|
            options.check_hashes_limit = limit.downcase
          end
          parser.on("--ni", "--no-image-analysis", "No image analysis (not yet implemented)") do
            options.image_analysis = false
          end
          parser.on("--na", "--no-audio-analysis", "No audio analysis") { options.audio_analysis = false }
          parser.on("--nj", "--no-j2k-headers", "Skip J2K codestream header inspection") do
            options.j2k_headers = false
          end
          parser.on("--no-schema", "Skip schema checks") { options.schema_validate = false }
          parser.on("-s", "--as-asset-store", "Merge all collected AssetMap dictionaries") do
            options.as_asset_store = true
          end
          parser.on("--symlinks", "Discover DCPs through top-level staging directory links") do
            options.follow_symlinks = true
          end
          parser.on("-l", "--logfile path", String, "Write full report to logfile") { |path| options.logfile = path }
          parser.on("--la", "--logfile-append path", String, "Append full report to logfile") do |path|
            options.logfile_append = path
          end
          parser.on("--autolog", "Write full report to $DCP_INSPECT_DIR") { options.logfile_autolog = true }
          parser.on("-L", "--overwrite-logfile", "Overwrite an existing logfile") do
            options.overwrite_logfile = true
          end
          parser.on("--dump-model path", String, "Write the InspectionRun model as JSON (use - for stdout)") do |path|
            options.dump_model = path
          end
          parser.on("--dump-result path", String, "Write the complete structured result as JSON") do |path|
            options.dump_result = path
          end
          parser.on("--tfs", "Use fullscreen InspectionRun dashboard output") { options.tfs = true }
          parser.on("-v", "--verbosity cutout", Array, "Select one or more report channels") do |values|
            selected = values.select { |value| VERBOSITY_CHOICES.include?(value) }
            options.verbosity = selected.empty? ? ["debug"] : selected
          end
          parser.on("-d", "--debug", "Run in the Ruby debugger") do
            options.debug = true
            begin
              require "debug"
            rescue LoadError => error
              warn error.message
              raise SystemExit, 11
            end
          end
          parser.on_tail("-h", "--help", "Display this screen") do
            puts parser
            raise SystemExit, 0
          end
          parser.on_tail("--version", "Display the version") do
            puts "#{program_name} v#{DcpInspect::VERSION}"
            raise SystemExit, 0
          end
        end
      end
      private_class_method :build_parser
    end
  end
end
