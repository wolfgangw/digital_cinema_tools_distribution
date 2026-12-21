# encoding: utf-8
require_relative "findings"
require_relative "mxf_tools"
require_relative "composition_inspection"
require_relative "orchestrator"
require_relative "metadata_checks"
require_relative "timing"
require_relative "markers"
require_relative "content_title"
require_relative "subtitle_inspection"
require_relative "media_inspection"
require_relative "composition_audio_inspection"
require_relative "audio_channels"
require_relative "picture_rates"
require_relative "screen_aspect_ratio"
require_relative "xml_constraints"
require_relative "log_writer"
require_relative "composition_reporting"
#
# dcp_inspect checks and validates DCPs (Digital Cinema Packages)
#
# 2011-2026 Wolfgang Woehl
#
# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation, either version 3 of the License, or
# (at your option) any later version.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with this program.  If not, see <http://www.gnu.org/licenses/>.
#
module DcpInspect
  module Inspection
    class Runtime
      include DcpInspect::Support::TimeFormatting
AppName = File.basename( $0 )
AppVersion = "v#{ DcpInspect::VERSION }"
XSDDir = File.expand_path('../../../xsd', __dir__)
#
# dcp_inspect is a tool for deep inspection and validation of digital
# cinema packages (DCP). This includes integrity checks, asset inspection,
# schema validation, signature and certificate verification and
# composition summaries
#
# Usage:
#
#   dcp_inspect --help
#   dcp_inspect /path/to/dir
#
# Installation:
#
#   See https://github.com/wolfgangw/digital_cinema_tools_distribution/wiki
#   for an easy-to-use setup script. This will install everything required.
#
# Features:
#
# - Will find and check all DCPs in a filesystem tree
#
# - Runs schema validation on all infrastructure files and DCSubtitle.
#   Validation errors will be reported but dcp_inspect will still try to
#   inspect the contents of non-valid files.
#
# - Checks and verifies signatures
#
# - Reports detailed composition information
#
# - Deep-inspects compositions. This includes composition type consistency
#   and completeness checks. dcp_inspect goes through some lengths to determine
#   a composition's type (SMPTE/Interop).
#
# - Checks presence and sanity of DCSubtitle resources
#
# - Reports in detail all errors encountered
#
# See [Examples](https://github.com/wolfgangw/backports/wiki/Example-output-from-dcp_inspect).
#
# Manual installation / Requirements:
#
#   If you prefer manual installation you will need the following:
#
#  - $ git clone git://github.com/wolfgangw/backports.git
#  - asdcplib and its cli tools (http://www.cinecert.com/asdcplib/)
#  - Nokogiri, a ruby wrapper for libxml2 (gem install nokogiri)
#  - dcp_inspect requires xsd/ next to it.
#
#   Run
#     $ git pull
#   in backports to keep up-to-date.
#
#
# Thanks to the Nokogiri team. You're a wicked crew.
# Thanks to Julik for the Timecode library used in earlier versions.
#   https://github.com/guerilla-di/timecode
# Thanks to Mattias Mattsson for DCSubtitle.v1.mattsson.xsd and
#   great feedback from Göteborg International Film Festival.
# Thanks to Mike Radford and Tammo Buhren for test materials.
# Thanks to Alexis Michaltsis for interesting test cases and feedback.
# Thanks to Lilian Lefranc for constant feedback and a donation
#   which clearly exceeded what can safely be called a gesture.
#   Appreciated and you rock.
# Thanks to Adrianne Jorge for a great user report from Sundance and Sarasota.
# Thanks to Terrence Meiczinger.
#

# ruby version and platform
RubyVersionPlatform = [ RUBY_ENGINE, RUBY_VERSION, RUBY_PLATFORM ].join( ' ' )

# Exit codes
DCP_OK = 0
DCP_ERROR = 1
NO_ARG = 2
TOO_MANY_ARGS = 3
ARG_NOT_A_DIR = 4
XML_CATALOG_NOT_FOUND = 5
XSD_STORE_NOT_FOUND = 6
BAD_HASH_LIMIT_ARG = 7
LOGFILE_WRITE_ERROR = 8
FILE_ACCESS_ERROR = 9
LOGFILE_EXISTS_ERROR = 10
GEM_LOAD_ERROR = 11
REQUIRED_COMMAND_NOT_FOUND = 12
ENV_DCP_INSPECT_DIR_NOT_SET = 13
DCP_INSPECT_DIR_NOT_WRITABLE = 14
AUTOLOGFILE_WRITE_ERROR = 15
MKFIFO_FAIL = 16
RMFIFO_FAIL = 17
USER_INTERRUPT = 18
RUBY_VERSION_NOT_SUPPORTED = 19
RUBY_TYPE_ERROR = 20
RUBY_EXCEPTION = 21
GRACEFUL_SHUTDOWN = 22
LIB_LOAD_ERROR = 23
RUBY_NAME_ERROR = 24
RUBY_ARGUMENT_ERROR = 25
# Exit code 26 used to report an obsolete fd/fdfind version. Discovery is now
# implemented with Ruby's standard library, so the value remains reserved for
# compatibility with callers that may have recorded it.
REQUIRED_COMMAND_FDFIND_VERSION_TOO_OLD = 26
NO_VALID_AUTOLOG_FILENAME = 27

# Constants
PictureBitrateMaxDCI = 250.0 # Mb/s
PictureBitrateMaxDCISafetyMargin = 2.0 # percent
PictureBitrateMaxDCISafe = ( PictureBitrateMaxDCI / 100 * ( 100 - PictureBitrateMaxDCISafetyMargin ) ).round( 2 )

# Required libs
required_libs = [
  'optparse',
  'pathname',
  'shellwords',
  'openssl',
  'stringio',
  'json',
  'io/console',
  'fileutils',
  'open3',
  'date',
]
if RUBY_VERSION < '3.4'
  required_libs << 'base64'
end
missing_libs = []
required_libs.each do |lib|
  begin
    require lib
  rescue LoadError => e
    puts e.inspect
    missing_libs << lib
  end
end
if missing_libs.any?
  raise DcpInspect::Inspection::Error.new(
    "Ruby installation (#{RubyVersionPlatform}) is missing required libraries (#{missing_libs.join(', ')})",
    LIB_LOAD_ERROR
  )
end
# Required gems
required_gems = [
  'nokogiri',
  'ttfunk',
]
if RUBY_VERSION >= '3.4'
  required_gems << 'base64'
end
missing_gems = []
required_gems.each do |gem|
  begin
    require gem
  rescue LoadError => e
    puts e.inspect
    missing_gems << gem
  end
end
if missing_gems.any?
  raise DcpInspect::Inspection::Error.new(
    "Please run 'gem install #{missing_gems.join(' ')}' and try again",
    GEM_LOAD_ERROR
  )
end

# * lib/logger.rb
DLogger = DcpInspect::UI::DLogger
TFSColor = DcpInspect::UI::TFSColor
TFSRenderer = DcpInspect::UI::TFSRenderer
TFSLogger = DcpInspect::UI::TFSLogger

InspectionEvent = DcpInspect::Model::InspectionEvent
CheckResult = DcpInspect::Model::CheckResult
InspectionRun = DcpInspect::Model::InspectionRun
DcpPackage = DcpInspect::Model::DcpPackage
ModelNode = DcpInspect::Model::ModelNode
AssetMap = DcpInspect::Model::AssetMap
PackingList = DcpInspect::Model::PackingList
CompositionPlaylist = DcpInspect::Model::CompositionPlaylist
Reel = DcpInspect::Model::Reel
ReelAsset = DcpInspect::Model::ReelAsset
DcpAsset = DcpInspect::Model::DcpAsset

attr_reader :logger, :options, :dashboard

def initialize(options:, logger: nil, stdout: $stdout, dashboard: nil, started_at: Time.now)
  @options = options
  @dashboard = dashboard
  @tfs_dashboard = dashboard
  @logger = logger || DLogger.new('', options, stdout)
  @started_at = started_at
  @run_datetime = time_to_datetime(started_at)
  @asdcplib_version = MxfTools.asdcplib_version.join('.')
  @dashboard.asdcplib_version = @asdcplib_version if @dashboard
  @filesystem_walker = DcpInspect::FilesystemWalker.new
  @schema_store = DcpInspect::XML::SchemaStore.new(XSDDir)
  @document_reader = DcpInspect::XML::DocumentReader.new(
    logger: @logger,
    mxf_inspector: ->(file) { inspect_mxf(file) }
  )
  @c14n_available = Nokogiri::XML::Document.new.respond_to?('canonicalize')
  @check_hashes_hits = 0
  @check_hashes_limit_hits = 0
  @check_hashes_png_hits = 0
  @check_hashes_limit_nice = hash_limit_label(options.check_hashes_limit)
  @signed_cpls_count = 0
  @signed_cpls_verified_count = 0
  @signed_pkls_count = 0
  @signed_pkls_verified_count = 0
  @encrypted_compositions = 0

  validate_schema_store!
end

def call(path)
  @mxf_metadata = {}
  @media_inspections = {}
  @mca_headers = {}
  inspection = dcp_inspect(options, path)
  print_inspection_messages(inspection) unless logger.is_quiet
  inspection
end

def backend_description
  detail = filesystem_walker.fd_command ? " (#{filesystem_walker.fd_command})" : ''
  "#{filesystem_walker.backend}#{detail}"
end

private

def validate_schema_store!
  unless File.directory?(XSDDir)
    raise DcpInspect::Inspection::Error.new("Local XSD store #{XSDDir} not found", XSD_STORE_NOT_FOUND)
  end

  catalog = File.join(XSDDir, 'catalog.xml')
  return if File.file?(catalog)

  raise DcpInspect::Inspection::Error.new("Local XML Catalog #{catalog} not found", XML_CATALOG_NOT_FOUND)
end

def hash_limit_label(limit)
  return nil if limit == :no_limit
  return bytes_from_nice_bytes(limit).to_k if limit =~ /\d+(\.?\d+)?(kb|mb|gb)/

  raise DcpInspect::Inspection::Error.new(
    "Option --hash-limit argument #{limit.inspect} does not compute. Use an integer or decimal with KB, MB, or GB",
    BAD_HASH_LIMIT_ARG
  )
end

public

class ::Nokogiri::XML::Document
  def collect_all_namespaces_href_keys
    xpath( "//namespace::*" ).inject( {} ) do |hash, ns|
      ( hash[ ns.href ] ||= [] ) << ns.prefix unless ( hash[ ns.href ] and hash[ ns.href ].include? ns.prefix )
      hash
    end
  end
end


include MxfTools

# lib/magic_strings.rb
MStr = DcpInspect::Inspection::Vocabulary


class ::Numeric
  TERA = 1099511627776.0
  GIGA = 1073741824.0
  MEGA = 1048576.0
  KILO = 1024.0
  def to_k
    case
    when self == 1 then '1 Byte'
    when self < KILO then "%d Bytes" % self
    when self < MEGA then "%.1f KB" % ( self / KILO )
    when self < GIGA then "%.1f MB" % ( self / MEGA )
    when self < TERA then "%.1f GB" % ( self / GIGA )
    else "%.1f TB" % ( self / TERA )
    end
  end
end


# turn items like '100KB' or '1.5 GB' to bytes
def bytes_from_nice_bytes( nice_bytes )
  parts = nice_bytes.downcase.split( /(kb|mb|gb)/ )
  n = Float( parts.first )
  if parts[ 1 ]
    case parts[ 1 ]
    when 'kb'
      n * Numeric::KILO.to_i
    when 'mb'
      n * Numeric::MEGA.to_i
    when 'gb'
      n * Numeric::GIGA.to_i
    end
  else
    n
  end
end

# package path helper
def package( relative_path )
  File.join( @package_dir, relative_path )
end

def print_inspection_messages( inspection )
  inspection[ :errors ].map { |e| @logger.errors [ 'Error', e ].join( ': ' ) }
  inspection[ :hints ].map { |e| @logger.hints [ 'Hint', e ].join( ': ' ) }
  inspection[ :siginfo ].map { |e| @logger.siginfo [ 'Siginfo', e ].join( ': ' ) }
  inspection[ :info ].map { |e| @logger.info [ 'Info', e ].join( ': ' ) }
end

DC_Signer_Crypto_Compliance = DcpInspect::Crypto::SignerCompliance
DC_Signature_Verification = DcpInspect::Crypto::SignatureVerification

Eta = DcpInspect::Progress::Eta

def detect_terminal_size
  return nil unless IO.console

  lines, columns = IO.console.winsize
  { :columns => columns, :lines => lines }
rescue IOError, SystemCallError
  nil
end

def digest_with_etabar( digest_algorithm, title, file, pbar_width, looks_like, options, logger )
  size = File.size file
  chunksize = 1_048_576
  structured_tfs = tfs_dashboard && logger.equal?(@logger)

  dgst = OpenSSL::Digest.new( digest_algorithm )
  eta = Eta.new( title, pbar_width, looks_like, structured_tfs ? nil : detect_terminal_size, options, logger )
  report_progress = lambda do |percentage|
    if structured_tfs
      eta.update(percentage)
      tfs_dashboard.report_hash_progress(percent: percentage, eta: time_string(eta.eta), elapsed: time_string(eta.elapsed))
    else
      eta.update_terminal(percentage)
    end
  end
  report_progress.call(0)

  bytes_read = 0
  last_percentage = 0
  File.open( file, 'rb' ) do |io|
    while ( chunk = io.read( chunksize ) )
      dgst.update chunk
      bytes_read += chunk.bytesize
      percentage = size.zero? ? 100 : [ ( bytes_read * 100 / size ), 100 ].min
      next unless percentage > last_percentage

      # Report the observed progress once, rather than replaying every integer
      # percentage crossed by this read (100 redraws for a small asset).
      report_progress.call(percentage)
      last_percentage = percentage
    end
  end
  report_progress.call(100) if last_percentage < 100

  return dgst.digest, eta
end

# lib/xml.rb
#
# FIXME
# Looking only at the first prefix returned from collect_all_namespaces_href_keys
# for a given namespace will fall on its nose when there would be multiple prefixes
# for the same namespace. E.g. I think in a Signature it would be entirely valid to
# use different prefixes for different portions, all evaluating to the same namespace.
#
# Good enough for now but ktfim
#
def namespace_prefix( doc, ns )
  @document_reader.namespace_prefix(doc, ns)
end

def schema_validate_xml( xml, file )
  errors = Array.new
  asdcp_type = xml.root.node_name
  # find schema match
  case asdcp_type
    # special handling as DCSubtitle files are not namespaced
  when 'DCSubtitle'
    xsd_file = SubtitleInspection::INTEROP_SUBTITLE_SCHEMAS[ xml.root[ 'Version' ] || '1.0' ]
    unless xsd_file
      return false, unknown_interop_schema_findings(xml).map { |finding| "#{file}: #{finding[:message]}" }
    end
  else
    case asdcp_type
    when 'AssetMap'
      # see fhg
      xsd_file = ( MStr::Schemas[ xml.namespaces[ 'xmlns' ] ] or MStr::Schemas[ xml.namespaces[ 'xmlns:am' ] ] )
    else
      xsd_file = ( MStr::Schemas[ xml.namespaces[ 'xmlns' ] ] )
    end
  end
  if xsd_file
    validation_errors = @schema_store.validate(xml, xsd_file)
  else
    if xml.namespaces.empty?
      errors << "Could not determine Schema (no namespace provided) ❌"
      return false, errors
    else
      errors << "Could not determine Schema for #{ xml.namespaces.inspect } ❌"
      return false, errors
    end
  end
  if validation_errors.empty?
    return true, errors
  else
    validation_errors.each do |e|
      errors << "Schema check ❌: #{ File.basename xsd_file } #{ file } line #{ e.line }: #{ e }"
    end
    return false, errors
  end
end

def validate_document_schema(findings, xml, source_file, id, type_indicator, model:, inspection_run:, check_label: nil, report_suffix: nil)
  label = check_label || "#{type_indicator} #{id}"
  valid, validation_errors = schema_validate_xml(xml, source_file)
  validation_errors.each { |error| findings.error("#{type_indicator} #{id}: #{error}", subject: model) }
  if model
    model.schema_status = valid ? 'OK' : 'Errors'
    inspection_run&.add_check(model, :schema, valid ? :ok : :error, label)
  end
  report_line = "#{label}: Schema check: #{valid ? 'OK ✅' : "Errors ❌ (See #{error_output})"}#{report_suffix}"
  [valid, report_line]
rescue StandardError => e
  message = "#{type_indicator} #{id.nil? ? id.inspect : id}: Exception in Schema check ❌: #{e.message}"
  findings.error(message, subject: model)
  if model
    model.schema_status = 'Errors'
    inspection_run&.add_check(model, :schema, :error, message)
  end
  [false, message]
end

# Encoding, XML declaration, DOCTYPE, CDATA and prefixes are not seen by
# schema validation. Returns true if any finding is an error
def record_xml_constraints(findings, xml, profile, prefix, inspection_run, model)
  constraint_findings = XmlConstraints.findings(xml.source_bytes, xml, profile)
  constraint_findings.each do |severity, message|
    findings.add(severity, "#{prefix}: #{message}", subject: model)
    inspection_run.add_check(model, :xml_constraints, severity, "#{prefix}: #{message}") if model
  end
  constraint_findings.any? { |severity, _message| severity == :error }
end

def check_signature( xml )
  DC_Signature_Verification.new(xml, desired_role: %w[CompositionPlaylist PackingList].include?(xml.root.name) ? 'CS' : nil)
end

def record_signature_findings(findings, signature_result, id, type_indicator, subject: nil)
  failed = false
  signature_result.identity_errors.each do |message|
    findings.error("#{type_indicator} #{id}: #{message}", subject: subject)
    failed = true
  end
  if (crypto = signature_result.crypto)
    crypto.errors[:context].each_value do |errs|
      errs.each do |err|
        findings.error("#{type_indicator} #{id}: Certificate validation ❌: #{err}", subject: subject)
        failed = true
      end
    end
    crypto.hints[:context].each_value do |hint_list|
      hint_list.each { |hint| findings.hint("#{type_indicator} #{id}: Signature: #{hint}", subject: subject) }
    end
    crypto.siginfo[:context].each_value do |info_list|
      info_list.each { |infoblob| findings.add_siginfo("#{type_indicator} #{id}: Signature: #{infoblob}", subject: subject) }
    end
    if crypto.siginfo[:expired_certs].any?
      amount_expired = crypto.siginfo[:expired_certs].size
      findings.add_siginfo(
        "\e[1m#{type_indicator} #{id}: Signature: #{type_indicator} has #{amount_expired} expired #{plural('certificate', amount_expired)}. This is not an error\e[22m",
        subject: subject
      )
    end
  end
  unless signature_result.verified?
    findings.error("#{type_indicator} #{id}: Signature verification failure ❌:\n\t#{signature_result.messages.join("\n\t")}", subject: subject)
    failed = true
  end
  failed
end

def verify_document_signature(findings, xml, id, type_indicator, model:, inspection_run:, report_lines:)
  return [nil, false] unless @c14n_available

  signature_result = check_signature(xml)
  failed = false
  unless signature_result.signature_node.empty?
    failed = record_signature_findings(findings, signature_result, id, type_indicator, subject: model)
  end
  if model
    model.signature_status = signature_result.messages.last
    inspection_run&.add_check(model, :signature, signature_result.check_status, signature_result.messages.last, signature_result.verification_details)
  end
  report_lines << "#{type_indicator} #{id}: #{signature_result.messages.last}"
  unless signature_result.signature_node.empty?
    report_lines.concat(build_signer_issuer_short_report(signature_result, type_indicator))
  end
  [signature_result, failed]
end

# FIXME
# returns xml or false.
# in addition to xml all kinds of stuff will be examined here
# hence the hoopla to skip expected errors from non-xml.
# still: what an appalling method
def get_xml_of_type( asdcp_type, file, errors, errors_status )
  @document_reader.read_type(asdcp_type, file, errors, errors_status)
end

def xml?( file )
  @document_reader.xml(file)
end

# FIXME Rather brittle mechanism here. I'd like to have infrastructure types show up (CompositionPlaylist, PackingList, DCSubtitle, DCMetadata)
def get_asset_uuid( file )
  @document_reader.asset_uuid(file)
end

def inspect_mxf(file)
  @mxf_metadata ||= {}
  return @mxf_metadata[file] if @mxf_metadata.key?(file)

  @mxf_metadata[file] = MxfTools.mxf_inspect(file)
end

def inspect_pkl_asset_type(file, declared, namespace)
  format = { MStr::Interop_pkl => 'Interop', MStr::Smpte_pkl => 'SMPTE' }[namespace]
  return [] unless format

  metadata = inspect_mxf(file)
  if metadata
    kind = case metadata['EssenceType']
           when MStr::Pictures, MStr::Stereoscopic_pictures, MStr::Mpeg2 then :picture
           when MStr::Audio then :sound
           else :mxf
           end
  else
    header = File.binread(file, 12) || ''.b
    kind = if header.start_with?("\x89PNG\r\n\x1a\n".b)
      :png
    elsif ["\x00\x01\x00\x00".b, 'OTTO', 'true', 'typ1'].include?(header.byteslice(0, 4))
      :font
    else
      document = xml?(file)
      { 'CompositionPlaylist' => :cpl, 'DCSubtitle' => :subtitle }[document && document.root.name]
    end
  end
  MetadataChecks.type_errors(format, declared, kind, mxf: !metadata.nil?)
rescue SystemCallError, IOError => error
  ["Could not inspect asset Type: #{error.message}"]
end

# And the error goes to ...
def error_output
  where = Array.new
  where << 'below' if @logger.prints_errors
  where << 'with increased verbosity' if ! @logger.prints_errors
  where << "in autolog at #{ ENV[ 'DCP_INSPECT_DIR' ] }" if @logger.writes_autolog
  where << 'in autolog with option --autolog' if ! @logger.writes_autolog
  where << "in #{ @logger.logfile }" if @logger.writes_logfile
  where << 'in a logfile with option --logfile' if ! @logger.writes_logfile
  return where.join ' or '
end


def build_signer_issuer_short_report(signature_result, type_moniker)
  return [] unless signature_result.crypto && signature_result.crypto.context.size >= 2

  signer_not_before_dt = time_to_datetime(signature_result.crypto.context[0].not_before)
  signer_not_after_dt = time_to_datetime(signature_result.crypto.context[0].not_after)
  issuer_not_before_dt = time_to_datetime(signature_result.crypto.context[1].not_before)
  issuer_not_after_dt = time_to_datetime(signature_result.crypto.context[1].not_after)
  report = []
  report << "#{type_moniker} Signer:        (#{datetime_friendly_mmmddyyyy signer_not_before_dt}-#{datetime_friendly_mmmddyyyy signer_not_after_dt}) #{signature_result.signer_name}" if signature_result.signer_name
  report << "#{type_moniker} Signer Issuer: (#{datetime_friendly_mmmddyyyy issuer_not_before_dt}-#{datetime_friendly_mmmddyyyy issuer_not_after_dt}) #{signature_result.signer_issuer}" if signature_result.signer_issuer
  report
end

include DcpInspect::Inspection::Runtime::CompositionAudioInspection
include DcpInspect::Inspection::Runtime::MediaInspection
include DcpInspect::Inspection::Runtime::SubtitleInspection
include DcpInspect::Inspection::Runtime::CompositionInspection
include DcpInspect::Inspection::Runtime::Orchestrator

def write_model_dump( options, inspection )
  return unless options.dump_model
  return unless inspection && inspection[ :inspection_run ]

  begin
    model_json = JSON.pretty_generate( inspection[ :inspection_run ].to_h ) + "\n"
    if options.dump_model == '-'
      puts model_json
    else
      File.write( options.dump_model, model_json )
      tfs_dashboard&.result_path("Model JSON", options.dump_model)
      @logger.info "Wrote inspection model to #{ options.dump_model }"
    end
  rescue StandardError => e
    @logger.info "Could not write inspection model #{ options.dump_model.inspect }: #{ e.message }"
    raise DcpInspect::Inspection::Error.new("Could not write inspection model #{options.dump_model.inspect}: #{e.message}", LOGFILE_WRITE_ERROR)
  end
end

def write_result_dump( options, inspection )
  return unless options.dump_result
  return unless inspection

  payload = inspection.merge(
    :inspection_run => inspection[ :inspection_run ]&.to_h
  )
  File.write(options.dump_result, JSON.pretty_generate(payload) + "\n")
  tfs_dashboard&.result_path("Result JSON", options.dump_result)
rescue StandardError => e
  @logger.info "Could not write inspection result #{ options.dump_result.inspect }: #{ e.message }"
  raise DcpInspect::Inspection::Error.new("Could not write inspection result #{options.dump_result.inspect}: #{e.message}", LOGFILE_WRITE_ERROR)
end


def with_dashboard_activity(phase, cpl, reel = nil, asset_id = nil, &work)
  return yield unless tfs_dashboard && cpl

  subject = reel && cpl.reel(reel).assets.find { |asset| asset.id == asset_id }
  tfs_dashboard.during(phase, subject || cpl, &work)
end

def tfs_dashboard
  defined?( @tfs_dashboard ) && @tfs_dashboard ? @tfs_dashboard : nil
end


def write_logfiles(options, args, environment: ENV)
  destinations = []
  if options.logfile_autolog
    name = if environment['DCP_INSPECT_AUTOLOG_NAME_IS_BASENAME']
      Pathname(args[0]).basename.to_s
    else
      [Pathname(args[0]).realpath.to_s.gsub('/', '___').gsub(/\s/, '_'),
        @run_datetime.to_s.gsub(/\D/, '-'), AppVersion.delete('.'), rand(65_536).to_s(16)].join('_') + ".#{AppName}"
    end
    destinations << [File.join(environment.fetch('DCP_INSPECT_DIR'), name), false, true, AUTOLOGFILE_WRITE_ERROR, 'autolog']
  end
  destinations << [options.logfile, false, options.overwrite_logfile, LOGFILE_WRITE_ERROR, 'logfile'] if options.logfile
  destinations << [options.logfile_append, true, false, LOGFILE_WRITE_ERROR, 'logfile additions'] if options.logfile_append
  failures = []
  destinations.each do |path, append, overwrite, status, label|
    begin
      written = LogWriter.write(path, @logger.full_log_blob, append: append, overwrite: overwrite)
      recovery = written[:recovered] ? " (shortened overlong filename requested as #{path.inspect})" : ''
      tfs_dashboard&.result_path(label, written[:path])
      @logger.info "See #{label} at #{written[:path]}#{recovery}"
    rescue SystemCallError, IOError => error
      message = "Cannot write #{label} at #{path.inspect}: #{error.message}"
      @logger.info message
      failures << DcpInspect::Inspection::Error.new(message, status)
    end
  end
  # Try every requested destination before reporting failure; this also retains
  # partial logs at the other destinations when one write fails.
  raise failures.first unless failures.empty?
end

#

    end
  end
end
