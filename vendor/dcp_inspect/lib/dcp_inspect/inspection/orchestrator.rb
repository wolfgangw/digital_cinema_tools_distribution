# frozen_string_literal: true

require_relative 'asset_map_chunks'

module DcpInspect
  module Inspection
    class Runtime
      module Orchestrator
        def filesystem_walker
          @filesystem_walker ||= DcpInspect::FilesystemWalker.new
        end

        def report_filesystem_warnings
          filesystem_walker.warnings.each do |warning|
            @logger.info "Filesystem traversal warning: #{warning}"
          end
        end

        def find_assetmap_candidates(package_dir)
          am_candidates = filesystem_walker.assetmap_candidates(package_dir, follow_symlinks: options.follow_symlinks)
          report_filesystem_warnings
          am_candidates.each { |candidate| @logger.debug candidate }
          am_candidates
        rescue DcpInspect::FilesystemWalker::TraversalError => error
          @logger.info error.message
          raise DcpInspect::Inspection::Error.new(error.message, FILE_ACCESS_ERROR)
        end

        def find_regular_files(root)
          files = filesystem_walker.files(root)
          report_filesystem_warnings
          files
        rescue DcpInspect::FilesystemWalker::TraversalError => error
          @logger.info error.message
          raise DcpInspect::Inspection::Error.new(error.message, FILE_ACCESS_ERROR)
        end

        def dcp_inspect(options, arg)
          findings = Findings.new
          composition_summaries = []
          inspection_run = InspectionRun.new(arg)
          if (dashboard = tfs_dashboard)
            dashboard.track_findings(findings)
            dashboard.attach_run(inspection_run, arg)
          end

          @package_dir = arg
          @logger.info "Searching Assetmaps at #{@package_dir}"

          am_files, am_rejects, parsed_ams = discover_assetmaps(options, findings, inspection_run)
          am_state = process_assetmaps(am_files, parsed_ams, options, findings, inspection_run)
          pkl_state = process_packing_lists(am_state, options, findings, inspection_run)
          inspect_compositions(am_state, pkl_state, composition_summaries, options, findings, inspection_run)

          pkls = am_state[:pkls].flatten
          cpls = pkl_state[:cpls].flatten
          build_final_summary(arg, am_files, am_rejects, pkls, cpls, pkl_state, composition_summaries, options, findings)

          {
            errors: findings.errors,
            hints: findings.hints,
            siginfo: findings.siginfo,
            info: findings.info,
            am_files: am_files,
            pkls: pkls,
            cpls: cpls,
            pkls_missing: am_state[:pkls_missing],
            cpls_missing: pkl_state[:cpls_missing],
            inspection_run: inspection_run
          }
        end

        private

        def discover_assetmaps(options, findings, inspection_run)
          candidates = find_assetmap_candidates(@package_dir)
          if options.follow_symlinks
            filesystem_walker.warnings.each { |warning| findings.hint("Filesystem traversal warning: #{warning}") }
          end

          rejects = []
          parsed = {}
          if candidates.empty?
            findings.add_info('No Assetmap candidates found')
          else
            @logger.debug "Found #{amount('Assetmap candidate', candidates)} ✅:"
          end

          accepted = []
          candidates.each do |candidate|
            am_file = package(candidate)
            xml, _errors, _status = get_xml_of_type('AssetMap', am_file, findings.errors, false)
            if xml
              parsed[candidate] = xml
              accepted << candidate
              am_id = get_asset_uuid(am_file)
              assetmap_model = inspection_run.assetmap(am_id || am_file, path: am_file, absolute_path: am_file, present: true)
              if options.schema_validate
                _valid, schema_line = validate_document_schema(
                  findings, xml, am_file, am_id, 'AM',
                  model: assetmap_model,
                  inspection_run: inspection_run,
                  check_label: "AM candidate #{am_id.nil? ? am_id.inspect : am_id}",
                  report_suffix: ": #{am_file}"
                )
                @logger.debug schema_line
              end
            else
              @logger.debug "AM candidate #{am_file.inspect}: Not XML"
              rejects << candidate
            end
          end

          rejects.each { |reject| @logger.debug "Not AM: #{reject}" }
          @logger.debug ''
          [accepted, rejects, parsed]
        end

        def process_assetmaps(am_files, parsed_ams, options, findings, inspection_run)
          @logger.debug "Found #{amount('Assetmap', am_files)}"
          state = {
            dict: [],
            asset_roots: {},
            unresolved_maps: [],
            pkls: [],
            pkls_missing: []
          }

          am_files.each_with_index do |am_file, index|
            process_assetmap(am_file, parsed_ams[am_file] || xml?(package(am_file)), index, state, findings, inspection_run)
          end

          if options.as_asset_store
            merged_dict = {}
            state[:dict].each { |d| merged_dict.merge!(d) { |_k, v1, v2| v1 || v2 } }
            state[:unresolved_maps] = [state[:unresolved_maps].reduce({}, :merge)]
            state[:dict] = [merged_dict]
            state[:pkls] = [state[:pkls].flatten]
          end

          log_discovered_pkls(state)
          state
        end

        def process_assetmap(am_file, xml, index, state, findings, inspection_run)
          am_errors = false
          state[:dict] << {}
          state[:pkls] << []
          state[:pkls_missing] << []
          state[:unresolved_maps] << {}

          am_base = File.dirname(am_file)
          am_ns = xml.root.namespace&.href
          unless am_ns
            findings.error("Assetmap '#{am_file}' has no namespace")
            return
          end
          ns = { 'am' => am_ns }
          am_id = MetadataChecks.document_id(xml)

          unless am_id.empty?
            assetmap_model = inspection_run.assetmap(
              am_id,
              path: am_file,
              absolute_path: package(am_file),
              base: am_base,
              namespace: am_ns,
              present: true
            )

            am_errors = true if validate_assetmap_filename_and_namespace(am_id, am_file, am_ns, findings, assetmap_model)
            am_errors = true if record_xml_constraints(findings, xml, :assetmap, "AM #{am_id}", inspection_run, assetmap_model)

            assets = xml.root.xpath('am:AssetList/am:Asset', ns)
            MetadataChecks.duplicate_ids(assets.xpath('am:Id', ns)).each do |id|
              findings.error("AM #{am_id}: Duplicate Asset Id #{id} ❌", subject: assetmap_model)
              am_errors = true
            end
            assetmap_model.asset_count = assets.size

            @logger.debug "AM #{am_id}: #{am_file}"
            @logger.debug "AM #{am_id} lists #{amount('asset', assets.size)}:"

            error_mark = findings.error_count
            mapping = AssetMapChunks.new(xml.root, package(am_base), am_ns, am_ns == MStr::Smpte_am, "AM #{am_id}", findings.errors, findings.hints)
            state[:unresolved_maps][index] = mapping.unresolved

            assets.each do |asset|
              asset_failed = process_assetmap_asset(asset, ns, am_id, am_ns, am_base, index, mapping, state, findings, inspection_run)
              am_errors ||= asset_failed
            end

            am_errors ||= findings.errors_since?(error_mark)
            check_outsider_files(am_id, am_file, am_base, mapping, findings, assetmap_model)
          else
            findings.error("Assetmap '#{am_file}' has no Id")
            am_errors = true
          end

          am_errors = true if verify_assetmap_pkls(am_id, index, state, findings, inspection_run)
          @logger.debug "There were errors ❌. See AM #{am_id} errors #{error_output}" if am_errors
          @logger.debug nil
        end

        def validate_assetmap_filename_and_namespace(am_id, am_file, am_ns, findings, assetmap_model)
          case am_ns
          when MStr::Smpte_am
            return false if File.basename(am_file) == 'ASSETMAP.xml'

            findings.error("AM #{am_id}: #{am_file.inspect}: SMPTE Assetmap file cannot be named #{File.basename(am_file).inspect}. Must be named \"ASSETMAP.xml\"", subject: assetmap_model)
            true
          when MStr::Interop_am
            return false if File.basename(am_file) == 'ASSETMAP'

            findings.error("AM #{am_id}: #{am_file.inspect}: Interop Assetmap file cannot be named #{File.basename(am_file).inspect}. Must be named \"ASSETMAP\"", subject: assetmap_model)
            true
          else
            findings.error("AM #{am_id}: #{am_file.inspect}: Alleged AM file has invalid namespace #{am_ns.inspect}", subject: assetmap_model)
            true
          end
        end

        def process_assetmap_asset(asset, ns, am_id, am_ns, am_base, index, mapping, state, findings, inspection_run)
          failed = false
          listed_id = MetadataChecks.identifier(asset.at_xpath('am:Id', ns)&.text)
          path = mapping.resolve(asset, listed_id)
          if listed_id.empty?
            findings.error("AM #{am_id}: Asset Id missing ❌: #{path}", subject: inspection_run.assetmaps[am_id])
            return true
          end

          if listed_id.downcase !~ MStr::Uuid_re
            findings.error("AM #{am_id}: Listed in Assetmap: Not a UUID: #{path}: #{listed_id}")
            failed = true
          end

          if path
            mapped_path = Pathname(File.join(am_base, path)).cleanpath.to_s
            state[:dict][index][listed_id] = mapped_path
            state[:asset_roots][mapped_path] = mapping.directory
            asset_file = package(mapped_path)
            present = File.exist?(asset_file)
            asset_model = inspection_run.asset(
              listed_id,
              assetmap_id: am_id,
              assetmap_path: mapped_path,
              absolute_path: asset_file,
              present: present
            )
            @logger.debug "#{listed_id}: #{mapped_path}#{present ? '' : ' (file missing) ❌'}"

            if present
              if File.zero?(asset_file)
                message = "AM #{am_id}: Empty asset file (0 bytes) ❌: #{listed_id}: #{mapped_path}"
                findings.error(message, subject: asset_model)
                inspection_run.add_check(asset_model, :size, :error, message)
                failed = true
              end
              asset_id = get_asset_uuid(asset_file)
              if asset_id
                unless asset_id.downcase =~ MStr::Uuid_re
                  findings.error("AM #{am_id}: Asset UUID: Not a UUID ❌: #{asset_file}: #{asset_id}", subject: asset_model)
                  failed = true
                end
                if listed_id.downcase != asset_id.downcase
                  findings.error("AM #{am_id}: UUID mismatch ❌: #{asset_file}: Listed: #{listed_id} Asset: #{asset_id}", subject: asset_model)
                  failed = true
                elsif listed_id != asset_id
                  findings.hint("AM #{am_id}: UUID case mismatch: #{asset_file}: Listed: #{listed_id} Asset: #{asset_id}", subject: asset_model)
                end
              end
            else
              findings.error("AM #{am_id}: Listed asset file missing ❌: #{listed_id}: #{path}: #{asset_file}", subject: asset_model)
              failed = true
            end
          else
            model = inspection_run.asset(listed_id, assetmap_id: am_id, present: false)
            inspection_run.add_check(model, :mapping, :error, "AssetMap mapping unresolved; whole-asset checks skipped")
          end

          is_pkl, pkl_bool_error = assetmap_packing_list_flag(asset, ns, am_id, am_ns, listed_id, findings)
          failed ||= pkl_bool_error
          if is_pkl
            if path
              mapped = state[:dict][index][listed_id]
              inspection_run.packing_list(
                listed_id,
                assetmap_id: am_id,
                path: mapped,
                absolute_path: package(mapped),
                present: File.exist?(package(mapped))
              )
              state[:pkls][index] << listed_id
            else
              findings.error("AM #{am_id}: Found alleged PackingList asset #{listed_id} has an unresolved chunk mapping. Skipping PKL inspection ❌")
              failed = true
            end
          end

          if state[:dict][index][listed_id]
            file_basename = File.basename(state[:dict][index][listed_id])
            if file_basename =~ MStr::Uuid_particle_re && file_basename.match(MStr::Uuid_particle_re)[0] != listed_id
              findings.hint("Asset UUID and filename UUID component mismatch: #{listed_id} -> #{file_basename}")
            end
          end

          failed
        end

        def assetmap_packing_list_flag(asset, ns, am_id, am_ns, listed_id, findings)
          packing_list = asset.at_xpath('am:PackingList', ns)
          return [false, false] unless packing_list

          case am_ns
          when MStr::Interop_am
            [true, false]
          when MStr::Smpte_am
            case packing_list.text.strip
            when 'true', '1' then [true, false]
            when 'false', '0' then [false, false]
            else
              findings.error("AM #{am_id}: Asset #{listed_id}: Invalid SMPTE PackingList boolean #{packing_list.text.inspect}; expected true, false, 1 or 0")
              [false, true]
            end
          else
            [false, false]
          end
        end

        def check_outsider_files(am_id, am_file, am_base, mapping, findings, assetmap_model)
          am_base_absolute = File.expand_path(am_base, @package_dir)
          dcp_files = mapping.declared_paths.map { |p| File.join(am_base, p) }
          dcp_files << am_file
          %w[VOLINDEX VOLINDEX.xml].each do |volindex|
            candidate = File.join(am_base_absolute, volindex)
            dcp_files << candidate if File.exist?(candidate)
          end
          dcp_files = dcp_files.map { |path| File.expand_path(path, @package_dir) }.sort_by(&:downcase)

          outsider_files = (find_regular_files(am_base_absolute) - dcp_files)
            .map { |path| path.split("#{am_base_absolute}/")[1] }
          return if outsider_files.empty?

          message = "AM #{am_id}: Found #{amount('file', outsider_files)} outside of AM (#{File.basename(am_base)}): #{outsider_files.map(&:inspect).join(', ')}"
          findings.hint(message, subject: assetmap_model)
          @logger.debug message
        end

        def verify_assetmap_pkls(am_id, index, state, findings, inspection_run)
          failed = false
          @logger.debug "AM #{am_id} lists #{amount('PKL', state[:pkls][index])}:"
          state[:pkls][index].each do |pkl_id|
            pkl_file = package(state[:dict][index][pkl_id])
            present = File.exist?(pkl_file)
            pkl_model = inspection_run.packing_list(
              pkl_id,
              assetmap_id: am_id,
              path: state[:dict][index][pkl_id],
              absolute_path: pkl_file,
              present: present
            )
            if present
              @logger.debug "PKL file present ✅: #{pkl_id}: #{pkl_file}"
            else
              state[:pkls_missing][index] << pkl_id
              message = "AM #{am_id}: PKL file missing ❌: #{pkl_id}: #{pkl_file}"
              findings.error(message, subject: pkl_model)
              failed = true
              @logger.debug message
            end
          end
          state[:pkls_missing][index].each { |pkl_id| state[:pkls][index].delete(pkl_id) }
          failed
        end

        def log_discovered_pkls(state)
          @logger.debug "Found #{amount('Package', state[:pkls].flatten)}"
          state[:pkls].each_with_index do |am_pkls, index|
            am_pkls.each do |pkl_id|
              next unless state[:dict][index][pkl_id]

              pkl_file = package(state[:dict][index][pkl_id])
              status = File.exist?(pkl_file) ? 'present ✅' : 'missing ❌'
              @logger.debug "PKL file #{status}: #{pkl_id}: #{pkl_file}"
            end
          end
          @logger.debug '' unless state[:pkls].empty?
        end

        def process_packing_lists(am_state, options, findings, inspection_run)
          pkl_state = {
            cpls: [],
            cpl_contexts: [],
            cpls_missing: [],
            store_hashes: Hash.new { |hash, id| hash[id] = [] },
            packages_size_listed: 0,
            packages_size_actual: 0
          }

          am_state[:pkls].each_with_index do |am_pkls, index|
            pkl_state[:cpls] << []
            pkl_state[:cpl_contexts] << []
            pkl_state[:cpls_missing] << []
            am_pkls.each do |pkl_id|
              process_packing_list(pkl_id, index, am_state, pkl_state, options, findings, inspection_run)
            end
          end

          log_discovered_cpls(am_state, pkl_state, findings)
          pkl_state
        end

        def document_identity_error(xml, expected_id)
          return 'Document namespace missing' unless xml.root.namespace

          id = MetadataChecks.document_id(xml)
          return 'Document Id missing' if id.empty?
          "Document Id #{id} does not match listed Id" unless id.casecmp?(expected_id)
        end

        def process_packing_list(pkl_id, index, am_state, pkl_state, options, findings, inspection_run)
          pkl_errors = false
          dictionary = am_state[:dict][index]
          pkl_file = package(dictionary[pkl_id])
          pkl_model = inspection_run.packing_list(
            pkl_id,
            path: dictionary[pkl_id],
            absolute_path: pkl_file,
            present: File.exist?(pkl_file)
          )

          xml, _errors, pkl_errors = get_xml_of_type('PackingList', pkl_file, findings.errors, pkl_errors)
          package_size_listed = nil
          package_size_actual = nil

          if xml
            @logger.debug "PKL #{pkl_id}: #{pkl_file}"
            pkl_namespace = xml.root.namespace&.href

            if options.schema_validate
              valid, schema_line = validate_document_schema(findings, xml, pkl_file, pkl_id, 'PKL', model: pkl_model, inspection_run: inspection_run)
              pkl_errors ||= !valid
              @logger.debug schema_line
            end

            if (reason = document_identity_error(xml, pkl_id))
              message = "PKL #{pkl_id}: #{reason} ❌: #{pkl_file}"
              findings.error(message, subject: pkl_model)
              inspection_run.add_check(pkl_model, :identity, :error, message)
              return unless pkl_namespace
              pkl_errors = true
            end

            if record_xml_constraints(findings, xml, pkl_namespace == MStr::Smpte_pkl ? :smpte : :interop, "PKL #{pkl_id}", inspection_run, pkl_model)
              pkl_errors = true
            end

            sig_report = []
            signature_result, sig_failed = verify_document_signature(findings, xml, pkl_id, 'PKL', model: pkl_model, inspection_run: inspection_run, report_lines: sig_report)
            pkl_errors ||= sig_failed
            sig_report.each { |line| @logger.debug line }
            if signature_result
              @signed_pkls_verified_count += 1 if signature_result.check_status == :ok
              @signed_pkls_count += 1 unless signature_result.signature_node.empty?
            end

            pkl_unsigned = xml.xpath('//*[local-name()="Signature" and namespace-uri()="http://www.w3.org/2000/09/xmldsig#"]').empty?
            pkl_encrypted_asset_ids = []
            xml.remove_namespaces!

            pkl_annotation_text = xml.xpath('/PackingList/AnnotationText').text
            pkl_model.annotation = pkl_annotation_text.empty? ? '[Empty]' : pkl_annotation_text
            @logger.debug "PKL #{pkl_id}: AnnotationText: #{pkl_model.annotation}"

            package_size_listed = 0
            package_size_actual = 0
            pkl_cpls = []

            pkl_assets = xml.xpath('//Asset')
            MetadataChecks.duplicate_ids(pkl_assets.xpath('Id')).each do |id|
              findings.error("PKL #{pkl_id}: Duplicate Asset Id #{id} ❌", subject: pkl_model)
              pkl_errors = true
            end

            pkl_hashes = options.as_asset_store ? pkl_state[:store_hashes] : Hash.new { |hash, id| hash[id] = [] }
            pkl_assets.each do |asset|
              id = MetadataChecks.identifier(asset.at_xpath('Id')&.text)
              digest = asset.at_xpath('Hash')&.text.to_s.gsub(/\s+/, '')
              pkl_hashes[id] << { pkl_id: pkl_id, hash: digest } unless id.to_s.empty? || digest.empty?
            end

            pkl_model.asset_count = pkl_assets.size
            @logger.debug "PKL #{pkl_id} lists #{amount('asset', pkl_assets.size)}"
            pkl_asset_ids = pkl_assets.map { |asset| MetadataChecks.identifier(asset.at_xpath('Id')&.text) }.reject(&:empty?)
            pkl_dict = options.as_asset_store ? dictionary : dictionary.select { |id, _| pkl_asset_ids.include?(id) }

            hash_priorities = {}
            hash_jobs = []
            preview_pkl_assets_and_cpls(pkl_assets, pkl_id, index, dictionary, pkl_cpls, pkl_state[:cpls][index], hash_priorities, findings, inspection_run)

            pkl_assets.each_with_index do |asset, pkl_asset_order|
              listed_inc, actual_inc, asset_failed = validate_pkl_asset(
                asset, pkl_asset_order, pkl_id, pkl_file, pkl_namespace, dictionary,
                am_state[:unresolved_maps][index], hash_priorities, hash_jobs,
                pkl_encrypted_asset_ids, options, findings, inspection_run
              )
              package_size_listed += listed_inc
              package_size_actual += actual_inc
              pkl_errors ||= asset_failed
            end

            pkl_errors = true if run_hash_jobs(hash_jobs, findings, inspection_run, options)

            if pkl_namespace == MStr::Smpte_pkl && pkl_unsigned && pkl_encrypted_asset_ids.any?
              message = "PKL #{pkl_id}: Unsigned SMPTE PKL lists observed encrypted essence. DCI DCSS 5.5.2.3 requires signing such Packing Lists for transport integrity. PKL signing does not establish CPL ContentAuthenticator compatibility or determine a KDM formulation."
              findings.hint(message, subject: pkl_model)
              @logger.debug message
              inspection_run.add_check(pkl_model, :unsigned_encrypted, :hint, message, { encrypted_asset_ids: pkl_encrypted_asset_ids.uniq })
            end

            declared_sizes = pkl_assets.map { |asset| Timing.units(asset.xpath('Size').text) }
            package_size_listed = declared_sizes.sum if declared_sizes.all?
            pkl_model.package_size_listed = declared_sizes.all? ? package_size_listed : nil
            pkl_model.package_size_actual = package_size_actual
            size_report = package_size_actual == package_size_listed ? package_size_actual.to_k : "#{package_size_actual.to_k} (Listed: #{package_size_listed.to_k})"
            @logger.debug "PKL #{pkl_id}: Package size: #{size_report}"

            pkl_errors = true if collect_pkl_cpls(
              pkl_id, index, pkl_cpls, pkl_hashes, pkl_asset_ids, dictionary, pkl_dict,
              am_state[:unresolved_maps][index], pkl_state, options, findings, inspection_run
            )
          else
            message = "Not a PackingList: #{pkl_file}"
            findings.error(message, subject: pkl_model)
            @logger.debug message
            pkl_errors = true
          end

          if package_size_listed
            pkl_state[:packages_size_listed] += package_size_listed
            pkl_state[:packages_size_actual] += package_size_actual
          end

          @logger.debug "There were errors ❌. See PKL #{pkl_id} errors #{error_output}" if pkl_errors
          @logger.debug ''
        end

        def preview_pkl_assets_and_cpls(pkl_assets, pkl_id, _index, dictionary, pkl_cpls, all_cpls, hash_priorities, findings, inspection_run)
          pkl_assets.each do |asset|
            id = MetadataChecks.identifier(asset.at_xpath('Id')&.text)
            next if id.empty?

            type = asset.xpath('Type').text
            asset_path = dictionary[id]
            asset_file = asset_path ? package(asset_path) : nil
            inspection_run.asset(
              id,
              packing_list_id: pkl_id,
              packing_list_path: asset_path,
              absolute_path: asset_file,
              present: asset_file ? File.exist?(asset_file) : false,
              type: type.empty? ? '[Type not specified in PKL]' : type,
              size_listed: asset.xpath('Size').text.to_i
            )

            next unless type =~ %r{text/xml} && asset_file && File.exist?(asset_file)

            cpl_xml, _errors, _status = get_xml_of_type('CompositionPlaylist', asset_file, findings.errors, false)
            next unless cpl_xml

            pkl_cpls << id unless pkl_cpls.include?(id)
            all_cpls << id unless all_cpls.include?(id)
            inspection_run.composition(id, packing_list_id: pkl_id, path: asset_path, absolute_path: asset_file, present: true)
            next if document_identity_error(cpl_xml, id)

            register_cpl_hash_priorities(hash_priorities, cpl_xml, pkl_cpls.index(id) || 0)
            preview_cpl_model(inspection_run, cpl_xml, dictionary, pkl_id, id)
          end
        end

        def validate_pkl_asset(asset, pkl_asset_order, pkl_id, pkl_file, pkl_namespace, dictionary, unresolved_map, hash_priorities, hash_jobs, pkl_encrypted_asset_ids, options, findings, inspection_run)
          failed = false
          listed_inc = 0
          actual_inc = 0

          id = MetadataChecks.identifier(asset.at_xpath('Id')&.text)
          if id.empty?
            findings.error("PKL #{pkl_id}: Asset Id missing ❌ (asset #{pkl_asset_order + 1})", subject: inspection_run.packing_lists[pkl_id])
            return [0, 0, true]
          end
          type = asset.xpath('Type').text
          if type.empty?
            findings.error("PKL #{pkl_id}: Asset type not specified: #{id}")
            failed = true
          end

          asset_path = dictionary[id]
          asset_file_for_model = asset_path ? package(asset_path) : nil
          asset_model = inspection_run.asset(
            id,
            packing_list_id: pkl_id,
            packing_list_path: asset_path,
            absolute_path: asset_file_for_model,
            present: asset_file_for_model ? File.exist?(asset_file_for_model) : false,
            type: type.empty? ? '[Type not specified in PKL]' : type,
            size_listed: asset.xpath('Size').text.to_i
          )

          type_label = type.empty? ? '[Type not specified in PKL]' : type
          path_status = if asset_path
            File.exist?(asset_file_for_model) ? asset_path : "#{asset_path} (missing) ❌"
          else
            'Asset UUID not in assetmap dictionary'
          end
          @logger.debug "#{id}: #{type_label}: #{path_status}"

          if dictionary.key?(id)
            asset_file = package(dictionary[id])
            size_listed = asset.xpath('Size').text.to_i

            if File.exist?(asset_file)
              if pkl_namespace == MStr::Smpte_pkl && inspect_mxf(asset_file)&.fetch('EncryptedEssence', nil) == 'Yes'
                pkl_encrypted_asset_ids << id
              end
              inspect_pkl_asset_type(asset_file, type, pkl_namespace).each do |message|
                full = "PKL #{pkl_id}: Asset #{id}: #{message} ❌"
                findings.error(full, subject: asset_model)
                failed = true
                inspection_run.add_check(asset_model, :type, :error, full) if asset_model
              end

              size_asset = File.size(asset_file)
              asset_model.size_actual = size_asset if asset_model
              if size_listed != size_asset
                findings.error("PKL #{pkl_id}: Size mismatch ❌: #{id}: PKL: #{size_listed} (#{size_listed.to_k}) Asset: #{size_asset} (#{size_asset.to_k})", subject: asset_model)
                failed = true
              end
              listed_inc += size_listed
              actual_inc += size_asset

              failed = true if queue_or_skip_asset_hash(
                asset, pkl_asset_order, pkl_id, pkl_file, id, type_label, asset_file, size_asset,
                asset_model, hash_priorities, hash_jobs, options, findings, inspection_run
              )
            else
              message = "PKL #{pkl_id}: Asset file missing ❌: #{id}: #{asset_file}"
              findings.error(message, subject: asset_model)
              if asset_model
                asset_model.hash_status = 'missing file'
                inspection_run.add_check(asset_model, :presence, :error, message)
              end
              failed = true
              listed_inc += size_listed
            end
          elsif asset_model && unresolved_map.key?(id)
            message = "PKL #{pkl_id}: Asset #{id} has an unresolved AssetMap mapping; size, hash and content unchecked"
            findings.hint(message, subject: asset_model)
            asset_model.hash_status = 'unchecked (unresolved mapping)'
            inspection_run.add_check(asset_model, :hash, :skipped, message)
            listed_inc += asset.xpath('Size').text.to_i
          else
            message = "Asset UUID not in assetmap dictionary: PKL #{pkl_id}: #{id} (#{type})"
            findings.error(message, subject: asset_model)
            if asset_model
              asset_model.hash_status = 'not in AssetMap'
              inspection_run.add_check(asset_model, :presence, :error, message)
            end
            failed = true
          end

          [listed_inc, actual_inc, failed]
        end

        def queue_or_skip_asset_hash(asset, pkl_asset_order, pkl_id, pkl_file, id, type_label, asset_file, size_asset, asset_model, hash_priorities, hash_jobs, options, findings, inspection_run)
          hash_nodes = asset.xpath('Hash')
          if hash_nodes.empty?
            message = "PKL #{pkl_id}: Hash element missing or bad content ❌: #{asset_file}: #{type_label}: #{id}"
            findings.error(message, subject: asset_model)
            if asset_model
              asset_model.hash_status = 'missing'
              inspection_run.add_check(asset_model, :hash, :error, message)
            end
            return true
          end

          hash_listed = hash_nodes.text
          asset_model.hash_expected = hash_listed if asset_model
          if hash_listed.empty?
            findings.error("PKL #{pkl_id}: Hash element is empty: See PKL file #{pkl_file} line #{hash_nodes.first.line}", subject: asset_model)
            message = "PKL #{pkl_id}: Asset has no associated hash value in metadata: #{id}: #{asset_file}: #{type_label}"
            findings.error(message, subject: asset_model)
            if asset_model
              asset_model.hash_status = 'empty'
              inspection_run.add_check(asset_model, :hash, :error, message)
            end
            @logger.debug "#{id}: Checking hash value: Asset has no associated hash value in metadata: See errors #{error_output}"
            return true
          end

          if !options.check_hashes
            if asset_model
              asset_model.hash_status = 'skipped'
              inspection_run.add_check(asset_model, :hash, :skipped, "Hash check skipped: #{asset_file}")
            end
            @logger.debug "#{id}: Hash check skipped: Path: #{asset_file}, Expected hash: #{hash_listed}"
          elsif options.skip_png_hashes && File.binread(asset_file, 8) == "\x89PNG\r\n\x1a\n".b
            @check_hashes_png_hits += 1
            message = "PKL #{pkl_id}: Hash check skipped (--np): PNG asset #{id}, Path #{asset_file}, Expected hash: #{hash_listed}"
            findings.hint(message, subject: asset_model)
            if asset_model
              asset_model.hash_status = 'skipped PNG (--np)'
              inspection_run.add_check(asset_model, :hash, :skipped, message)
            end
            @logger.debug message
          elsif options.check_hashes_limit == :no_limit || bytes_from_nice_bytes(options.check_hashes_limit) > size_asset
            @check_hashes_hits += 1
            hash_jobs << {
              priority: hash_priority_for_pkl_asset(id, asset.xpath('Type').text, pkl_asset_order, hash_priorities),
              id: id,
              pkl_id: pkl_id,
              asset_file: asset_file,
              asset_model: asset_model,
              hash_listed: hash_listed
            }
          else
            @check_hashes_limit_hits += 1
            message = "PKL #{pkl_id}: Hash check skipped: File size #{size_asset.to_k} > #{bytes_from_nice_bytes(options.check_hashes_limit).to_k} limit: Asset #{id}, Path #{asset_file}, Expected hash: #{hash_listed}"
            findings.hint(message, subject: asset_model)
            if asset_model
              asset_model.hash_status = 'skipped by size'
              inspection_run.add_check(asset_model, :hash, :skipped, message)
            end
            @logger.debug message
          end

          false
        end

        def run_hash_jobs(hash_jobs, findings, inspection_run, options)
          failed = false
          hash_jobs.sort_by { |job| job[:priority] }.each do |job|
            asset_model = job[:asset_model]
            etabar_title = "#{job[:id]}: Checking hash value:"
            if asset_model
              asset_model.hash_status = 'checking'
              inspection_run.event(:asset, asset_model, hash_status: 'checking')
            end
            hash_check, eta = digest_with_etabar('sha1', etabar_title, job[:asset_file], 20, '[= ]', options, @logger)
            hash_check_b64 = Base64.encode64(hash_check).chomp
            asset_model.hash_digest = hash_check_b64 if asset_model
            if job[:hash_listed] != hash_check_b64
              eta.preserve_terminal_title_with_message("Mismatch ❌ (#{time_string(eta.elapsed)})")
              message = "PKL #{job[:pkl_id]}: Hash mismatch ❌: #{job[:id]}: PKL: #{job[:hash_listed]} Asset: #{hash_check_b64}"
              findings.error(message, subject: asset_model)
              if asset_model
                asset_model.hash_status = 'mismatch'
                inspection_run.add_check(asset_model, :hash, :error, message)
              end
              failed = true
            else
              eta.preserve_terminal_title_with_message("OK ✅ (#{time_string(eta.elapsed)})")
              message = "Hash value: OK: #{job[:id]}: #{job[:asset_file]}: #{hash_check_b64}"
              findings.add_info(message)
              if asset_model
                asset_model.hash_status = 'OK'
                inspection_run.add_check(asset_model, :hash, :ok, message)
              end
            end
          end
          failed
        end

        def collect_pkl_cpls(pkl_id, index, pkl_cpls, pkl_hashes, pkl_asset_ids, dictionary, pkl_dict, unresolved_map, pkl_state, options, findings, inspection_run)
          failed = false
          @logger.debug "PKL #{pkl_id} lists #{amount('composition', pkl_cpls)}"
          pkl_cpls.each do |cpl_id|
            cpl_file = package(dictionary[cpl_id])
            present = File.exist?(cpl_file)
            cpl_model = inspection_run.composition(
              cpl_id,
              packing_list_id: pkl_id,
              path: dictionary[cpl_id],
              absolute_path: cpl_file,
              present: present
            )
            if present
              @logger.debug "CPL file present ✅: #{cpl_id}: #{cpl_file}"
              unless options.as_asset_store && pkl_state[:cpl_contexts][index].any? { |ctx| ctx[:cpl_id] == cpl_id }
                pkl_state[:cpl_contexts][index] << {
                  cpl_id: cpl_id,
                  pkl_id: pkl_id,
                  pkl_hashes: pkl_hashes,
                  pkl_asset_ids: pkl_asset_ids.dup,
                  resource_dict: dictionary,
                  unresolved_assets: unresolved_map,
                  dict: pkl_dict
                }
              end
            else
              pkl_state[:cpls_missing][index] << cpl_id
              message = "CPL #{cpl_id}: CPL file missing ❌: #{cpl_file}"
              findings.error(message, subject: cpl_model)
              @logger.debug message
              failed = true
            end
          end
          pkl_state[:cpls_missing][index].each { |cpl_id| pkl_state[:cpls][index].delete(cpl_id) }
          failed
        end

        def log_discovered_cpls(am_state, pkl_state, findings)
          all_cpls = pkl_state[:cpls].flatten
          if all_cpls.any?
            @logger.debug "Found #{amount('Composition', all_cpls)}"
            am_state[:dict].each_with_index do |dictionary, index|
              pkl_state[:cpls][index].each do |cpl_id|
                cpl_file = package(dictionary[cpl_id])
                if File.exist?(cpl_file)
                  @logger.debug "CPL file present ✅: #{cpl_id}: #{cpl_file}"
                else
                  message = "CPL #{cpl_id}: CPL file missing ❌: #{cpl_file}"
                  findings.error(message)
                  @logger.debug message
                end
              end
            end
          else
            @logger.info 'Found 0 Compositions'
          end
          @logger.debug ''
        end

        def inspect_compositions(am_state, pkl_state, composition_summaries, options, findings, inspection_run)
          audio_stats = {}
          cpl_inspection_contexts = pkl_state[:cpl_contexts].flatten
          cpl_context_counts = Hash.new(0)
          cpl_inspection_contexts.each { |ctx| cpl_context_counts[ctx[:cpl_id]] += 1 }
          cpl_titles = {}
          cpl_accounting = { signed_cpl_ids: {}, verified_cpl_ids: {}, encrypted_cpl_ids: {}, info_cpl_ids: {} }

          cpl_inspection_contexts.each do |context|
            dictionary = context[:dict]
            cpl_id = context[:cpl_id]
            next unless dictionary.include?(cpl_id)

            report = []
            cpl_file = package(dictionary[cpl_id])
            if File.exist?(cpl_file)
              xml = xml?(cpl_file)
              if xml
                if (reason = document_identity_error(xml, cpl_id))
                  model = inspection_run.compositions.fetch(cpl_id)
                  message = "CPL #{cpl_id}: #{reason} ❌: #{cpl_file}"
                  findings.error(message, subject: model)
                  inspection_run.add_check(model, :composition, :error, message)
                  validate_document_schema(findings, xml, cpl_file, cpl_id, 'CPL', model: model, inspection_run: inspection_run) if options.schema_validate
                  next
                end
                title_node = xml.root.element_children.find { |node| node.name == 'ContentTitleText' && node.namespace&.href == xml.root.namespace&.href }
                cpl_titles[cpl_id] = title_node&.text.to_s

                cpl_context = {
                  asset_roots: am_state[:asset_roots],
                  accounting: cpl_accounting,
                  pkl_hashes: context[:pkl_hashes],
                  pkl_asset_ids: context[:pkl_asset_ids],
                  pkl_id: context[:pkl_id],
                  resource_dict: context[:resource_dict],
                  unresolved_assets: context[:unresolved_assets],
                  dict_label: options.as_asset_store ? 'asset-store dictionary' : "PKL #{context[:pkl_id]} asset dictionary"
                }
                if cpl_context_counts[cpl_id] > 1
                  cpl_context[:report_context] = options.as_asset_store ? 'Asset-store context' : "PKL context: #{context[:pkl_id]}"
                  cpl_context[:summary_context] = options.as_asset_store ? 'asset-store' : "PKL #{context[:pkl_id].split('-').first}"
                end
                _composition_summary, report = cpl_inspect_xml(xml, dictionary, audio_stats, cpl_id, composition_summaries, findings, options, inspection_run, cpl_context)
              else
                findings.error("PKL listed CPL is not XML ❌: #{cpl_file}: #{cpl_id}")
              end
            else
              report << "CPL file missing ❌: #{cpl_file}"
            end
            report.each { |line| @logger.cpl line }
            @logger.cpl ''
          end

          MetadataChecks.duplicate_titles(cpl_titles).each do |duplicate|
            message = "Identical ContentTitleText #{duplicate[:title].inspect} in distinct CPLs #{duplicate[:cpl_ids].join(', ')}; review version naming (advisory, not a specification violation)"
            findings.hint(message)
            duplicate[:cpl_ids].each do |id|
              inspection_run.add_check(inspection_run.compositions[id], :duplicate_title, :hint, message, duplicate)
            end
          end
        end

        def signature_summary(signed_count, verified_count)
          summary = "#{signed_count} signed#{signed_count.positive? ? "/#{verified_count} verified" : ''}"
          summary += ' ❌' unless verified_count == signed_count
          summary
        end

        def elapsed_time(finished_at = Time.now)
          time_string([(finished_at - @started_at).round, 0].max)
        end

        def build_final_summary(arg, am_files, am_rejects, pkls, cpls, pkl_state, composition_summaries, options, findings)
          info = findings.info
          actual = pkl_state[:packages_size_actual]
          listed = pkl_state[:packages_size_listed]
          total_size = actual == listed ? actual.to_k : "#{actual.to_k} (Listed total: #{listed.to_k})"

          pkls_sig = signature_summary(@signed_pkls_count, @signed_pkls_verified_count)
          cpls_sig = signature_summary(@signed_cpls_count, @signed_cpls_verified_count)
          plaintext = cpls.size - @encrypted_compositions
          cpls_enc = "#{plaintext.positive? ? "#{plaintext} plaintext/" : ''}#{amount('KDM', @encrypted_compositions)} required)"
          am_info = "#{amount('Assetmap', am_files)}#{am_rejects.any? ? " (#{amount('candidate', am_files.size + am_rejects.size)}/#{amount('reject', am_rejects)})" : ''}"
          pkl_info = "#{amount('Package', pkls)} (#{pkls_sig})"
          cpl_info = "#{amount('Composition', cpls)} (#{cpls_sig}, #{cpls_enc}"

          composition_summaries.each do |composition_summary|
            info << composition_summary_oneliner(composition_summary)
            reference = composition_summary.dig(:sound, :iab_reference)
            info << reference[:text] if reference
          end
          info << "#{AppName} #{AppVersion} (asdcplib #{@asdcplib_version}, #{RubyVersionPlatform}) on #{datetime_friendly(@run_datetime)} (#{elapsed_time})"
          info << "Inspected #{Pathname(arg).realpath}"
          info << "Found #{amount('Package', pkls)} with total size #{total_size}"
          info << 'Hash checks skipped' if !options.check_hashes && pkls.any?
          if @check_hashes_limit_nice
            info << "Hash checks skipped for assets bigger than #{@check_hashes_limit_nice}"
            info << "Hash checks skipped by size for #{amount('asset', @check_hashes_limit_hits)} of #{@check_hashes_hits + @check_hashes_limit_hits + @check_hashes_png_hits} total"
          end
          info << "PNG asset hash checks skipped (--np): #{amount('asset', @check_hashes_png_hits)}" if options.skip_png_hashes && options.check_hashes
          info << 'Schema checks skipped' if !options.schema_validate && am_files.any?
          info << 'Audio analysis skipped' if !options.audio_analysis && cpls.any?
          info << 'J2K header inspection skipped' if !options.j2k_headers && cpls.any?
          info << "Found #{[am_info, pkl_info, cpl_info].join(', ')}"
          info << "#{amount('Error', findings.errors)}#{findings.errors.empty? ? ' ✅' : ' ❌'}, #{amount('Hint', findings.hints)}"
          tfs_dashboard.final_summary(info) if tfs_dashboard
        end
      end
    end
  end
end
