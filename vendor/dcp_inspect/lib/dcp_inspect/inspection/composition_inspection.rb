# frozen_string_literal: true

module DcpInspect
  module Inspection
    class Runtime
      module CompositionInspection
        EXPECTED_ESSENCE_TYPES = {
          'MainStereoscopicPicture' => [Vocabulary::Stereoscopic_pictures],
          'MainPicture' => [Vocabulary::Pictures, Vocabulary::Mpeg2],
          'MainSound' => [Vocabulary::Audio],
          'MainSubtitle' => [Vocabulary::Timed_text],
          'ClosedCaption' => [Vocabulary::Timed_text]
        }.freeze

        SUPPLEMENTAL_COUNTER_KEYS = {
          'MainPicture' => :main_picture,
          'MainStereoscopicPicture' => :main_picture,
          'MainSound' => :main_sound,
          'MainSubtitle' => :main_subtitle,
          'MainCaption' => :main_caption,
          'AuxData' => :aux_data
        }.freeze

        DCI_ASPECT_RATIOS = {
          1.896 => { abbrev: 'C', name: 'Full Container' },
          1.85 => { abbrev: 'F', name: 'Flat' },
          2.387 => { abbrev: 'S', name: 'Scope' },
          1.778 => { abbrev: 'HD', name: 'HD' }
        }.freeze

        def composition_summary_oneliner(composition_summary)
          context = composition_summary[:context].nil? ? '' : " (#{composition_summary[:context]})"
          fields = %i[
            content_title_text type crypto spatiality aspect resolution picture_bitrate_avg
            duration edit_rate kind_label sound_label package_label
          ].filter_map { |k| composition_summary[k] }
          "CPL #{composition_summary[:cpl_id]}#{context}: Composition summary: #{fields.join(', ')}"
        end

        def cpl_reel_asset_references(xml)
          return [] unless xml && xml.root && xml.root.namespace

          cpl_ns = xml.root.namespace.href
          cpl_ns_prefix = namespace_prefix(xml, cpl_ns)
          refs = []
          reels = xml.xpath("/#{cpl_ns_prefix}:CompositionPlaylist/#{cpl_ns_prefix}:ReelList/#{cpl_ns_prefix}:Reel")
          reels.each_with_index do |reel, index|
            reel_no = index + 1
            reel.xpath("#{cpl_ns_prefix}:AssetList/*").each do |asset|
              next if %w[CompositionMetadataAsset MainMarkers].include?(asset.node_name)

              asset_ns = asset.namespaces
              asset_id = MetadataChecks.identifier(asset.at_xpath("#{cpl_ns_prefix}:Id", asset_ns)&.text)
              next if asset_id.empty?

              key_id = asset.xpath("#{cpl_ns_prefix}:KeyId", asset_ns).text.to_s.split(':').last.to_s
              key_id = nil if key_id.empty?
              reference_rate = Timing.rate(asset.xpath("#{cpl_ns_prefix}:EditRate", asset_ns).text)
              intrinsic = Timing.units(asset.xpath("#{cpl_ns_prefix}:IntrinsicDuration", asset_ns).text)
              entry = Timing.units(asset.xpath("#{cpl_ns_prefix}:EntryPoint", asset_ns).text) || 0
              duration_node = asset.at_xpath("#{cpl_ns_prefix}:Duration", asset_ns)

              refs << {
                reel_no: reel_no,
                kind: asset.node_name,
                id: asset_id,
                intrinsic_duration: asset.xpath("#{cpl_ns_prefix}:IntrinsicDuration", asset_ns).text.to_i,
                entry_point: asset.xpath("#{cpl_ns_prefix}:EntryPoint", asset_ns).text.to_i,
                duration: duration_node ? Timing.units(duration_node.text) : (intrinsic && intrinsic - entry),
                edit_rate: reference_rate&.to_f,
                edit_rate_ratio: reference_rate&.to_s,
                key_id: key_id
              }
            end
          end
          refs
        end

        def register_cpl_hash_priorities(priorities, xml, cpl_order)
          cpl_reel_asset_references(xml).each_with_index do |ref, asset_order|
            priority = [0, cpl_order, ref[:reel_no].to_i, asset_order]
            current = priorities[ref[:id]]
            priorities[ref[:id]] = current ? [current, priority].min : priority
          end
        end

        def hash_priority_for_pkl_asset(asset_id, type, pkl_order, priorities)
          priorities[asset_id] || [type =~ %r{text/xml} ? 1 : 2, pkl_order, asset_id.to_s]
        end

        def preview_cpl_model(inspection_run, xml, dict, pkl_id, cpl_id)
          return unless inspection_run && xml && xml.root && xml.root.namespace

          cpl_ns = xml.root.namespace.href
          cpl_ns_prefix = namespace_prefix(xml, cpl_ns)

          cpl_path = dict ? dict[cpl_id] : nil
          cpl_file = cpl_path ? package(cpl_path) : nil
          cpl_type = cpl_type_for_namespace(cpl_ns)

          cpl_model = inspection_run.composition(
            cpl_id,
            packing_list_id: pkl_id,
            path: cpl_path,
            absolute_path: cpl_file,
            namespace: cpl_ns,
            type: cpl_type,
            present: cpl_file ? File.exist?(cpl_file) : nil
          )

          content_title_text = xml.xpath("/#{cpl_ns_prefix}:CompositionPlaylist/#{cpl_ns_prefix}:ContentTitleText").text
          cpl_model.title = content_title_text.empty? ? '[Empty]' : content_title_text
          if (lang = extract_title_language(content_title_text))
            cpl_model.language = lang
          end

          annotation_text = xml.xpath("/#{cpl_ns_prefix}:CompositionPlaylist/#{cpl_ns_prefix}:AnnotationText").text
          cpl_model.annotation = annotation_text.empty? ? '[Empty]' : annotation_text

          content_kind = xml.xpath("/#{cpl_ns_prefix}:CompositionPlaylist/#{cpl_ns_prefix}:ContentKind").text
          cpl_model.content_kind = content_kind.empty? ? '[Empty]' : content_kind

          issue_date = xml.xpath("/#{cpl_ns_prefix}:CompositionPlaylist/#{cpl_ns_prefix}:IssueDate").text
          cpl_model.issue_date = issue_date unless issue_date.empty?

          issuer = xml.at_xpath("/#{cpl_ns_prefix}:CompositionPlaylist/#{cpl_ns_prefix}:Issuer")
          cpl_model.issuer = issuer ? (issuer.text.empty? ? '[Empty]' : issuer.text) : '[Not present]'

          creator = xml.at_xpath("/#{cpl_ns_prefix}:CompositionPlaylist/#{cpl_ns_prefix}:Creator")
          cpl_model.creator = creator ? (creator.text.empty? ? '[Empty]' : creator.text) : '[Not present]'

          cpl_reel_asset_references(xml).each do |ref|
            reel_no = ref[:reel_no]
            cpl_model.reel(reel_no)
            asset_path = dict ? dict[ref[:id]] : nil

            inspection_run.reel_asset(
              cpl_id,
              reel_no,
              ref[:id],
              kind: ref[:kind],
              intrinsic_duration: ref[:intrinsic_duration],
              entry_point: ref[:entry_point],
              duration: ref[:duration],
              edit_rate: ref[:edit_rate],
              exact_edit_rate: Timing.rate(ref[:edit_rate_ratio]),
              key_id: ref[:key_id],
              details: 'CPL reference parsed; detailed checks pending',
              resolved: asset_path ? File.exist?(package(asset_path)) : false
            )
          end
        end

        def cpl_inspect_xml(xml, dict, audio_stats, cpl_id, composition_summaries, findings, options, inspection_run = nil, context = {})
          context ||= {}
          cpl_ns = xml.root.namespace.href
          cpl_ns_prefix = namespace_prefix(xml, cpl_ns)
          cpl_file = package(dict[cpl_id])
          composition_references = cpl_reel_asset_references(xml)

          state = {
            xml: xml,
            dict: dict,
            audio_stats: audio_stats,
            findings: findings,
            errors: findings.errors,
            hints: findings.hints,
            info: findings.info,
            options: options,
            inspection_run: inspection_run,
            context: context,
            accounting: context[:accounting] || {},
            dict_label: context[:dict_label] || 'Assetmap dictionary',
            ns: xml.collect_all_namespaces_href_keys,
            cpl_ns: cpl_ns,
            cpl_ns_prefix: cpl_ns_prefix,
            cpl_id: cpl_id,
            cpl_file: cpl_file,
            cpl_type: cpl_type_for_namespace(cpl_ns),
            cpl_errors: false,
            initial_error_count: findings.error_count,
            report: [],
            reels_report: [],
            composition_references: composition_references,
            title_references: composition_references.map { |ref| ref[:id] }.uniq,
            referenced_assets: [],
            referenced_assets_encrypted: [],
            referenced_assets_encrypted_inferred: [],
            referenced_assets_types: [],
            reels_references_complete: [],
            total_duration: 0,
            total_seconds: Rational(0),
            timing_complete: true,
            composition_edit_rates: [],
            broken_assets: [],
            reels_references: [],
            is_stereoscopic: [],
            picture_aspect_ratios: [],
            picture_resolutions: [],
            reel_levels: {},
            picture_bitrates_max: [],
            picture_bitrates_avg: [],
            sound_channel_formats: [],
            sound_channel_counts: [],
            sound_tracks: [],
            immersive_ids: [],
            iab_reference_frames: 0,
            observed_encrypted_assets: [],
            supplemental_refs: { main_picture: 0, main_sound: 0, main_subtitle: 0, main_caption: 0, aux_data: 0 },
            main_subtitle_tracks: []
          }

          inspect_cpl_header(state)
          inspect_cpl_reels(state)
          composition_summary = finalize_composition(state, composition_summaries)
          [composition_summary, state[:report]]
        end

        private

        def cpl_type_for_namespace(cpl_ns)
          case cpl_ns
          when MStr::Smpte_cpl then MStr::AssetTypeSmpte
          when MStr::Interop_cpl then MStr::AssetTypeInterop
          else MStr::AssetTypeUnknown
          end
        end

        def extract_title_language(content_title_text)
          token = content_title_text.split('_')[3]
          match = token&.match(/^[A-Z]{2,3}-[A-Za-z]{2,3}$/)
          match&.to_s
        end

        def inspect_cpl_header(state)
          xml = state[:xml]
          cpl_id = state[:cpl_id]
          cpl_ns = state[:cpl_ns]
          cpl_ns_prefix = state[:cpl_ns_prefix]
          cpl_file = state[:cpl_file]
          cpl_type = state[:cpl_type]
          report = state[:report]
          findings = state[:findings]
          errors = state[:errors]
          hints = state[:hints]
          info = state[:info]
          accounting = state[:accounting]
          inspection_run = state[:inspection_run]

          report << state[:context][:report_context] if state[:context][:report_context]

          if cpl_type == MStr::AssetTypeUnknown
            errors << "CPL #{cpl_id}: Default namespace unknown ❌: #{cpl_ns}: #{cpl_file}"
            errors << "CPL #{cpl_id}: Default namespace unknown ❌: This might be a dcp_inspect bug. If you think it is ..."
            errors << "CPL #{cpl_id}: Default namespace unknown ❌: ... please file an issue at https://github.com/wolfgangw/backports/issues/new"
            state[:cpl_errors] = true
          end
          state[:referenced_assets_types] << cpl_type

          cpl_model = inspection_run ? inspection_run.composition(
            cpl_id,
            path: state[:dict][cpl_id],
            absolute_path: cpl_file,
            namespace: cpl_ns,
            type: cpl_type,
            present: File.exist?(cpl_file)
          ) : nil
          state[:cpl_model] = cpl_model

          if state[:options].schema_validate
            valid, schema_line = validate_document_schema(findings, xml, cpl_file, cpl_id, 'CPL', model: cpl_model, inspection_run: inspection_run)
            state[:cpl_errors] ||= !valid
            report << schema_line
          end

          if record_xml_constraints(findings, xml, cpl_ns == MStr::Smpte_cpl ? :smpte : :interop, "CPL #{cpl_id}", inspection_run, cpl_model)
            state[:cpl_errors] = true
          end

          signature_result, sig_failed = verify_document_signature(findings, xml, cpl_id, 'CPL', model: cpl_model, inspection_run: inspection_run, report_lines: report)
          state[:signature_result] = signature_result
          state[:cpl_errors] ||= sig_failed
          if signature_result
            if signature_result.check_status == :ok && (!accounting[:verified_cpl_ids] || !accounting[:verified_cpl_ids][cpl_id])
              @signed_cpls_verified_count += 1
              accounting[:verified_cpl_ids][cpl_id] = true if accounting[:verified_cpl_ids]
            end
            if !signature_result.signature_node.empty? && (!accounting[:signed_cpl_ids] || !accounting[:signed_cpl_ids][cpl_id])
              @signed_cpls_count += 1
              accounting[:signed_cpl_ids][cpl_id] = true if accounting[:signed_cpl_ids]
            end
          end

          if cpl_id !~ MStr::Uuid_rfc4122_re
            report << "CPL Id:           #{cpl_id} [Not RFC-4122 compliant] ❌"
            errors << "CPL #{cpl_id}: Value of CompositionPlaylist:Id is not RFC-4122 compliant ❌"
            state[:cpl_errors] = true
          else
            report << "CPL Id:           #{cpl_id}"
          end

          report << "CPL file:         #{cpl_file}"
          report << "CPL type:         #{cpl_type} (#{cpl_ns})"
          cpl_model.type = cpl_type if cpl_model

          content_title_text = xml.xpath("/#{cpl_ns_prefix}:CompositionPlaylist/#{cpl_ns_prefix}:ContentTitleText").text
          state[:content_title_text] = content_title_text
          if content_title_text.empty?
            report << "ContentTitleText: [Empty] ❌"
            errors << "CPL #{cpl_id}: ContentTitleText is empty ❌"
            cpl_model.title = '[Empty]' if cpl_model
          else
            report << "ContentTitleText: #{content_title_text}"
            cpl_model.title = content_title_text if cpl_model
          end

          if (lang_aud_subs = extract_title_language(content_title_text))
            report << "\tLanguage audio and subtitles: #{lang_aud_subs}"
            cpl_model.language = lang_aud_subs if cpl_model
          end

          annotation_text = xml.xpath("/#{cpl_ns_prefix}:CompositionPlaylist/#{cpl_ns_prefix}:AnnotationText").text
          if annotation_text.empty?
            report << "AnnotationText:   [Empty]"
            cpl_model.annotation = '[Empty]' if cpl_model
          else
            report << "AnnotationText:   #{annotation_text}"
            cpl_model.annotation = annotation_text if cpl_model
          end

          inspect_cpl_content_kind(state)
          inspect_cpl_issue_date(state, info)
          inspect_cpl_issuer_and_creator(state, hints)
          inspect_cpl_cma_metadata(state)
        end

        def inspect_cpl_content_kind(state)
          xml = state[:xml]
          cpl_ns_prefix = state[:cpl_ns_prefix]
          cpl_id = state[:cpl_id]
          cpl_model = state[:cpl_model]
          report = state[:report]
          hints = state[:hints]

          nodeset = xml.xpath("/#{cpl_ns_prefix}:CompositionPlaylist/#{cpl_ns_prefix}:ContentKind")
          content_kind = nodeset.text
          content_kind_scope = nodeset.first&.attributes&.[]('scope')
          scope_is_default = false

          if content_kind.empty?
            hints << "CPL #{cpl_id}: ContentKind is empty. May lead to display issues in player UIs"
            report << "ContentKind:      [Empty]"
            cpl_model.content_kind = '[Empty]' if cpl_model
          else
            if content_kind_scope && content_kind_scope.value != MStr::Cpl_content_kind_default_scope
              hints << "CPL #{cpl_id}: ContentKind has non-standard scoped value #{content_kind.inspect}. May lead to display issues in player UIs"
              report << "ContentKind:      #{content_kind} [Non-standard scope #{content_kind_scope.value.inspect}]"
              cpl_model.content_kind = "#{content_kind} [Non-standard scope #{content_kind_scope.value.inspect}]" if cpl_model
            else
              scope_is_default = true
              if MStr::Cpl_standard_content.include?(content_kind)
                report << "ContentKind:      #{content_kind}"
                cpl_model.content_kind = content_kind if cpl_model
              else
                hints << "CPL #{cpl_id}: ContentKind has non-standard value #{content_kind.inspect}. May lead to display issues in player UIs"
                report << "ContentKind:      #{content_kind} [Non-standard value]"
                cpl_model.content_kind = "#{content_kind} [Non-standard value]" if cpl_model
              end
            end
          end

          state[:content_kind] = content_kind
          state[:content_kind_scope] = content_kind_scope
          state[:content_kind_scope_is_default] = scope_is_default
        end

        def inspect_cpl_issue_date(state, info)
          xml = state[:xml]
          cpl_ns_prefix = state[:cpl_ns_prefix]
          cpl_id = state[:cpl_id]
          cpl_model = state[:cpl_model]
          report = state[:report]
          errors = state[:errors]
          accounting = state[:accounting]
          content_title_text = state[:content_title_text]

          issue_date = xml.xpath("/#{cpl_ns_prefix}:CompositionPlaylist/#{cpl_ns_prefix}:IssueDate")
          if issue_date
            if issue_date.text.empty?
              errors << "CPL #{cpl_id}: IssueDate is empty ❌"
              state[:cpl_errors] = true
              report << "IssueDate:        [Empty -- See schema errors #{error_output}] ❌"
              cpl_model.issue_date = '[Empty]' if cpl_model
            else
              begin
                issue_date_dt = DateTime.parse(issue_date.text)
                now_dt = DateTime.now
              rescue StandardError
                errors << "CPL #{cpl_id}: Can not parse IssueDate #{issue_date.text.inspect} ❌"
                state[:cpl_errors] = true
              end
              if issue_date_dt
                unless accounting[:info_cpl_ids] && accounting[:info_cpl_ids][cpl_id]
                  if issue_date_dt >= now_dt
                    info << "CPL #{cpl_id}: Composition #{content_title_text.empty? ? '[ContentTitleText empty]' : content_title_text.inspect} was issued in the future: IssueDate #{issue_date.text.inspect} ahead of now (#{now_dt}) by #{distance_of_time_in_words(issue_date_dt, now_dt)}"
                  else
                    info << "CPL #{cpl_id}: Composition #{content_title_text.empty? ? '[ContentTitleText empty] ❌' : content_title_text.inspect} was issued #{distance_of_time_in_words(issue_date_dt, now_dt)} ago"
                  end
                  accounting[:info_cpl_ids][cpl_id] = true if accounting[:info_cpl_ids]
                end
                issue_date_friendly = datetime_friendly(issue_date_dt)
                report << "IssueDate:        #{issue_date.text} (#{issue_date_friendly})"
                cpl_model.issue_date = "#{issue_date.text} (#{issue_date_friendly})" if cpl_model
              end
            end
          else
            report << "IssueDate:        [Not present -- See schema errors #{error_output}]"
            cpl_model.issue_date = '[Not present]' if cpl_model
          end
        end

        def inspect_cpl_issuer_and_creator(state, hints)
          xml = state[:xml]
          cpl_ns_prefix = state[:cpl_ns_prefix]
          cpl_id = state[:cpl_id]
          cpl_model = state[:cpl_model]
          report = state[:report]

          issuer = xml.at_xpath("/#{cpl_ns_prefix}:CompositionPlaylist/#{cpl_ns_prefix}:Issuer")
          if issuer
            if issuer.attributes['language']&.value == MStr::Tkr_attr || issuer.attributes['lang']&.value == MStr::Tkr_attr
              report << "TKR Base URL:     #{issuer.text}"
              cpl_model.issuer = issuer.text if cpl_model
            elsif issuer.text.empty?
              hints << "CPL #{cpl_id}: Issuer is empty"
              report << 'Issuer:           [Empty]'
              cpl_model.issuer = '[Empty]' if cpl_model
            else
              report << "Issuer:           #{issuer.text}"
              cpl_model.issuer = issuer.text if cpl_model
            end
          else
            report << 'Issuer:           [Not present]'
            cpl_model.issuer = '[Not present]' if cpl_model
          end

          creator = xml.xpath("/#{cpl_ns_prefix}:CompositionPlaylist/#{cpl_ns_prefix}:Creator")
          if creator
            if creator.text.empty?
              hints << "CPL #{cpl_id}: Creator is empty"
              report << 'Creator:          [Empty]'
              cpl_model.creator = '[Empty]' if cpl_model
            else
              report << "Creator:          #{creator.text}"
              cpl_model.creator = creator.text if cpl_model
            end
          else
            report << 'Creator:          [Not present]'
            cpl_model.creator = '[Not present]' if cpl_model
          end
        end

        def inspect_cpl_cma_metadata(state)
          matches = state[:ns].keys & MStr::Composition_metadata_href
          return if matches.empty?

          cma = state[:xml].xpath('//meta:CompositionMetadataAsset/meta:*', 'meta' => matches.first)
          return unless cma

          state[:report] << 'CompositionMetadataAsset:'
          cma.each do |element|
            state[:report] << "                  #{element.node_name}: #{element.text.strip.gsub(/\n\s*/, ' ')}"
          end
        end

        def inspect_cpl_reels(state)
          cpl_ns_prefix = state[:cpl_ns_prefix]
          cpl_id = state[:cpl_id]
          reels = state[:xml].xpath("/#{cpl_ns_prefix}:CompositionPlaylist/#{cpl_ns_prefix}:ReelList/#{cpl_ns_prefix}:Reel")
          state[:reels] = reels
          state[:sound_windows] = Array.new(reels.size) { [] }
          state[:report] << "Number of Reels:  #{reels.size}"

          MetadataChecks.duplicate_ids(reels.xpath("#{cpl_ns_prefix}:Id")).each do |id|
            state[:errors] << "CPL #{cpl_id}: Duplicate Reel Id #{id} ❌"
            state[:cpl_errors] = true
          end

          reels.each_with_index { |reel, index| inspect_cpl_reel(state, reel, index) }
        end

        def inspect_cpl_reel(state, reel, index)
          reel_no = index + 1
          cpl_id = state[:cpl_id]
          cpl_ns_prefix = state[:cpl_ns_prefix]
          dict = state[:dict]
          cpl_reel = "CPL #{cpl_id}: Reel #{reel_no}"

          reel_model = state[:cpl_model]&.reel(reel_no)
          if MetadataChecks.identifier(reel.at_xpath("#{cpl_ns_prefix}:Id")&.text).empty?
            state[:findings].error("#{cpl_reel}: Reel Id missing ❌", subject: reel_model)
            state[:cpl_errors] = true
          end
          state[:reels_report] << "Reel #{reel_no}:"
          state[:reels_references][index] = {}
          durations = []
          edit_rates = []

          assets = reel.xpath("#{cpl_ns_prefix}:AssetList/*")
          picture_reference = assets.find { |node| %w[MainPicture MainStereoscopicPicture].include?(node.name) }
          picture_id = picture_reference&.at_xpath("#{cpl_ns_prefix}:Id")&.text&.split(':')&.last
          picture_meta = dict && dict[picture_id] && inspect_mxf(package(dict[picture_id]))
          subtitle_picture = picture_meta ? {
            picture_width: Timing.units(picture_meta['StoredWidth']),
            picture_height: Timing.units(picture_meta['StoredHeight'])
          } : {}

          asset_node_names = assets.map(&:node_name)
          assets_required_unique = asset_node_names - %w[ClosedCaption MainCaption ClosedSubtitle]
          if assets_required_unique.uniq.size != assets_required_unique.size
            state[:errors] << "#{cpl_reel}: Found duplicate asset kinds"
            state[:cpl_errors] = true
          end

          reel_ctx = {
            index: index,
            reel_no: reel_no,
            cpl_reel: cpl_reel,
            durations: durations,
            edit_rates: edit_rates,
            asset_node_names: asset_node_names,
            subtitle_picture: subtitle_picture
          }
          assets.each { |asset| inspect_cpl_reel_asset(state, reel_ctx, asset) }

          if edit_rates.empty? || edit_rates.include?(nil) || edit_rates.uniq.size != 1
            state[:reels_report] << "\tEditRate mismatch ❌"
            state[:composition_edit_rates] << nil
            state[:errors] << "#{cpl_reel}: EditRate mismatch ❌"
            state[:cpl_errors] = true
            state[:timing_complete] = false
          else
            state[:composition_edit_rates] << edit_rates.min
          end

          if durations.uniq.size != 1
            state[:reels_report] << "\tDuration mismatch ❌"
            state[:errors] << "#{cpl_reel}: Duration mismatch ❌: #{durations.inspect}"
            state[:cpl_errors] = true
            state[:timing_complete] = false
          elsif state[:composition_edit_rates].last && durations.first.positive?
            reel_duration = durations.first / state[:composition_edit_rates].last
            state[:total_duration] += durations.first
            state[:total_seconds] += reel_duration
            if edit_rates.min > 0 && reel_duration < 1
              state[:reels_report] << "\tReel duration less than 1 second ❌"
              state[:errors] << "#{cpl_reel}: Reel duration less than 1 second (#{format('%0.3f', reel_duration)} seconds, #{amount('frame', durations.first.to_i)}@#{edit_rates.min} fps) ❌"
              state[:cpl_errors] = true
            elsif edit_rates.min > 0 && reel_duration < 5 # Doremi TB 65 (2010-03-09)
              state[:hints] << "#{cpl_reel}: Reel duration less than 5 seconds. Doremi TB 65 suggests a 5 second minimum for safe playback on Doremi systems"
            end
          end
        end

        def inspect_cpl_reel_asset(state, reel_ctx, asset)
          return if %w[CompositionMetadataAsset MainMarkers].include?(asset.node_name)

          index = reel_ctx[:index]
          reel_no = reel_ctx[:reel_no]
          cpl_reel = reel_ctx[:cpl_reel]
          cpl_ns = state[:cpl_ns]
          cpl_ns_prefix = state[:cpl_ns_prefix]
          dict = state[:dict]
          errors = state[:errors]

          record_reel_reference_flags(state, index, asset)

          asset_ns = asset.namespaces
          asset_id = MetadataChecks.identifier(asset.at_xpath("#{cpl_ns_prefix}:Id", asset_ns)&.text)
          if asset_id.empty?
            label = "Reel #{reel_no} #{asset.node_name}"
            state[:findings].error("#{cpl_reel}: #{asset.node_name} Id missing ❌", subject: state[:cpl_model]&.reel(reel_no))
            state[:broken_assets] << label
            state[:referenced_assets] << { label => false }
            state[:timing_complete] = false
            state[:cpl_errors] = true
            return
          end
          check_cpl_pkl_hash_match(state, cpl_reel, asset, asset_ns, asset_id)

          intrinsic_duration = asset.xpath("#{cpl_ns_prefix}:IntrinsicDuration", asset_ns).text.to_i
          entry_point = asset.xpath("#{cpl_ns_prefix}:EntryPoint", asset_ns).text.to_i
          duration_node = asset.at_xpath("#{cpl_ns_prefix}:Duration", asset_ns)
          duration = duration_node ? duration_node.text.to_i : intrinsic_duration - entry_point
          timing_valid = validate_asset_timing(state, cpl_reel, asset, asset_ns, intrinsic_duration, entry_point, duration)
          cpl_key_id = asset.xpath("#{cpl_ns_prefix}:KeyId", asset_ns) ? asset.xpath("#{cpl_ns_prefix}:KeyId", asset_ns).text.split(':').last : nil

          edit_rate_text = asset.xpath("#{cpl_ns_prefix}:EditRate", asset_ns).text
          edit_rate = Timing.rate(edit_rate_text)
          unless edit_rate
            errors << "#{cpl_reel}: #{asset.node_name} invalid EditRate #{edit_rate_text.inspect}: numerator and denominator must be positive integers ❌"
            timing_valid = false
            state[:cpl_errors] = true
          end
          if duration <= 0 || entry_point >= intrinsic_duration || entry_point + duration > intrinsic_duration
            errors << "#{cpl_reel}: #{asset.node_name} invalid playback interval: IntrinsicDuration #{intrinsic_duration}, EntryPoint #{entry_point}, Duration #{duration} ❌"
            timing_valid = false
            state[:cpl_errors] = true
          end
          state[:timing_complete] = false unless timing_valid

          reel_ctx[:durations] << duration unless asset.node_name == 'MainMarkers'
          reel_ctx[:edit_rates] << edit_rate

          caption_track = nil
          if asset.node_name == 'MainSubtitle' && asset.namespace&.href == cpl_ns
            if timing_valid
              caption_track = OpenCaptions::Track.new(
                reel: reel_no,
                origin: state[:timing_complete] ? state[:total_seconds] : nil,
                edit_rate: edit_rate,
                entry_point: entry_point,
                duration: duration
              )
            end
            state[:main_subtitle_tracks] << caption_track
          end

          asset_ctx = {
            asset: asset,
            asset_ns: asset_ns,
            asset_id: asset_id,
            cpl_key_id: cpl_key_id,
            intrinsic_duration: intrinsic_duration,
            entry_point: entry_point,
            duration: duration,
            edit_rate: edit_rate,
            timing_valid: timing_valid,
            caption_track: caption_track
          }
          meta, meta_report, asset_file = resolve_and_inspect_reel_asset(state, reel_ctx, asset_ctx)

          if state[:options].audio_analysis && asset.node_name == 'MainSound'
            window = main_sound_window(asset_file, meta, entry_point, duration, edit_rate, timing_valid)
            state[:sound_windows][index] << window
            reel_audio = with_dashboard_activity('Reel loudness', state[:cpl_model], reel_no, asset_id) do
              programme_measurement([window], "CPL #{state[:cpl_id].split('-').first} R#{reel_no} MainSound", state[:audio_stats])
            end
            if reel_audio[:error]
              errors << "#{cpl_reel}: MainSound loudness failed: #{reel_audio[:error]}"
              state[:cpl_errors] = true
            end
            meta_report = [meta_report, reel_audio_report(reel_audio)].compact.join(', ')
          end

          if state[:inspection_run]
            asset_file_for_model = dict && dict[asset_id] ? package(dict[asset_id]) : nil
            state[:inspection_run].reel_asset(
              state[:cpl_id],
              reel_no,
              asset_id,
              kind: asset.node_name,
              intrinsic_duration: intrinsic_duration,
              entry_point: entry_point,
              duration: duration,
              edit_rate: edit_rate&.to_f,
              exact_edit_rate: edit_rate,
              key_id: cpl_key_id,
              details: meta_report,
              resolved: asset_file_for_model ? File.exist?(asset_file_for_model) : false
            )
          end

          begin
            state[:reels_report] << "#{format('%6s', duration)}  #{Timing.format_units(duration, edit_rate)} @ #{edit_rate}  Entry #{Timing.format_units(entry_point, edit_rate)}  #{asset_id.to_s.split('-').first}  #{asset.node_name}\t(#{meta_report})"
          rescue StandardError => e
            errors << "#{cpl_reel}: Duration #{duration}: EditRate #{edit_rate}: #{e.message}"
            state[:cpl_errors] = true
          end

          check_essence_type_match(state, cpl_reel, asset.node_name, meta) if meta
        end

        def record_reel_reference_flags(state, index, asset)
          cpl_ns = state[:cpl_ns]
          case asset.node_name
          when 'MainPicture', 'MainStereoscopicPicture'
            state[:reels_references][index][:picture] = true
            state[:is_stereoscopic][index] = (asset.node_name == 'MainStereoscopicPicture')
          when 'MainSound'
            state[:reels_references][index][:sound] = true
          when 'MainSubtitle'
            state[:reels_references][index][:subtitle] = true if asset.namespace&.href == cpl_ns
          when 'ClosedCaption', 'MainClosedCaption'
            if MStr::Closed_caption_elements[cpl_ns] == [asset.node_name, asset.namespace&.href]
              state[:reels_references][index][:caption] = true
            end
          end
        end

        def check_cpl_pkl_hash_match(state, cpl_reel, asset, asset_ns, asset_id)
          cpl_hash = asset.xpath("#{state[:cpl_ns_prefix]}:Hash", asset_ns).text.gsub(/\s+/, '')
          return if cpl_hash.empty?

          Array(state[:context].fetch(:pkl_hashes, {})&.fetch(asset_id, nil)).each do |declaration|
            next if cpl_hash == declaration[:hash]

            state[:errors] << "#{cpl_reel}: #{asset.node_name} #{asset_id}: CPL/PKL Hash mismatch ❌: CPL: #{cpl_hash} PKL #{declaration[:pkl_id]}: #{declaration[:hash]}"
            state[:cpl_errors] = true
          end
        end

        def validate_asset_timing(state, cpl_reel, asset, asset_ns, _intrinsic, _entry, _duration)
          valid = true
          %w[IntrinsicDuration EntryPoint Duration].each do |field|
            node = asset.at_xpath("#{state[:cpl_ns_prefix]}:#{field}", asset_ns)
            next if !node && field != 'IntrinsicDuration'
            next unless Timing.units(node&.text).nil?

            state[:errors] << "#{cpl_reel}: #{asset.node_name} #{field} must be a nonnegative integer ❌"
            valid = false
            state[:cpl_errors] = true
          end
          valid
        end

        def resolve_and_inspect_reel_asset(state, reel_ctx, asset_ctx)
          dict = state[:dict]
          return [nil, nil, nil] unless dict

          asset_id = asset_ctx[:asset_id]
          asset = asset_ctx[:asset]
          cpl_key_id = asset_ctx[:cpl_key_id]
          cpl_reel = reel_ctx[:cpl_reel]

          if dict[asset_id]
            asset_file = package(dict[asset_id])
            if File.exist?(asset_file)
              meta = inspect_mxf(asset_file)
              if meta
                meta_report = inspect_mxf_asset(state, reel_ctx, asset_ctx, asset_file, meta)
                [meta, meta_report, asset_file]
              else
                inspect_non_mxf_asset(state, reel_ctx, asset_ctx, asset_file)
              end
            else
              state[:broken_assets] << asset_id
              state[:referenced_assets] << { asset_id => false }
              state[:referenced_assets_types] << MStr::AssetTypeUnknown
              state[:referenced_assets_encrypted_inferred] << asset_id if cpl_key_id
              [nil, "Referenced asset file missing ❌: #{dict[asset_id]}", asset_file]
            end
          elsif state[:context][:unresolved_assets]&.key?(asset_id)
            state[:broken_assets] << asset_id
            state[:referenced_assets] << { asset_id => false }
            state[:referenced_assets_types] << MStr::AssetTypeUnknown
            state[:referenced_assets_encrypted_inferred] << asset_id if cpl_key_id
            [nil, "Referenced asset has an unresolved AssetMap mapping; content unchecked", nil]
          elsif asset.node_name == 'MainMarkers'
            [nil, "We have MainMarkers", nil]
          else
            state[:referenced_assets] << { asset_id => false }
            state[:referenced_assets_types] << MStr::AssetTypeUnknown
            meta_report = "Referenced asset file not listed in #{state[:dict_label]}; external dependency"
            state[:hints] << "#{cpl_reel}: #{asset.node_name}: #{meta_report}"
            if (counter_key = SUPPLEMENTAL_COUNTER_KEYS[asset.node_name])
              state[:supplemental_refs][counter_key] += 1
            end
            state[:referenced_assets_encrypted_inferred] << asset_id if cpl_key_id
            [nil, meta_report, nil]
          end
        end

        def inspect_mxf_asset(state, reel_ctx, asset_ctx, asset_file, meta)
          asset = asset_ctx[:asset]
          asset_id = asset_ctx[:asset_id]
          cpl_reel = reel_ctx[:cpl_reel]
          reel_no = reel_ctx[:reel_no]
          edit_rate = asset_ctx[:edit_rate]
          intrinsic_duration = asset_ctx[:intrinsic_duration]
          entry_point = asset_ctx[:entry_point]
          duration = asset_ctx[:duration]
          timing_valid = asset_ctx[:timing_valid]
          errors = state[:errors]
          hints = state[:hints]
          cpl_model = state[:cpl_model]
          inspection_run = state[:inspection_run]

          state[:immersive_ids] << asset_id if meta['EssenceType'] == MStr::Atmos
          media_result = with_dashboard_activity('Media inspection', cpl_model, reel_no, asset_id) do
            inspect_media_headers(asset_file, meta)
          end
          media_result = media_result.merge(reel: reel_no, asset_id: asset_id) if media_result
          media_timeline = state[:timing_complete] ? {
            start: state[:total_seconds],
            entry: entry_point,
            duration: duration,
            rate: edit_rate,
            per_unit: meta['EssenceType'] == MStr::Stereoscopic_pictures ? 2 : 1
          } : nil
          media_failed = record_media_headers(media_result, "#{cpl_reel}: #{asset.node_name} #{asset_id}", errors, hints, state[:report], inspection_run, cpl_model, media_timeline)
          state[:cpl_errors] ||= media_failed

          if asset_id !~ MStr::Uuid_rfc4122_re
            errors << "#{cpl_reel}: Listed asset Id #{asset_id} is not RFC-4122 compliant ❌"
            state[:cpl_errors] = true
          end

          asset_edit_rate = Timing.rate(meta['EditRate'] || meta['SampleRate'])
          unless asset_edit_rate
            errors << "#{cpl_reel}: Could not scrounge edit rate from #{asset.node_name} asset #{asset_id} ❌"
            state[:cpl_errors] = true
          end
          if edit_rate && asset_edit_rate && edit_rate != asset_edit_rate
            errors << "#{cpl_reel}: #{asset.node_name} EditRate #{edit_rate} does not match asset EditRate #{asset_edit_rate} ❌"
            state[:cpl_errors] = true
          end

          flags = media_result&.dig(:reference_frames)
          if flags && timing_valid && asset_edit_rate == edit_rate && entry_point + duration <= flags.size &&
              asset.node_name == 'AuxData' && reel_ctx[:asset_node_names].count('AuxData') == 1
            state[:iab_reference_frames] += flags.byteslice(entry_point, duration).count('1')
          end

          if %w[MainPicture MainStereoscopicPicture].include?(asset.node_name)
            inspect_picture_rates_and_aspect(state, reel_ctx, asset_ctx, meta)
          end

          case meta['Label Set Type']
          when 'MXF Interop'
            state[:referenced_assets] << { asset_id => true }
            state[:referenced_assets_types] << MStr::AssetTypeInterop
          when 'SMPTE'
            state[:referenced_assets] << { asset_id => true }
            state[:referenced_assets_types] << MStr::AssetTypeSmpte
          else
            state[:broken_assets] << asset_id
            state[:referenced_assets] << { asset_id => false }
            state[:referenced_assets_types] << MStr::AssetTypeUnknown
          end

          inspect_mxf_encryption(state, cpl_reel, asset, asset_id, asset_file, asset_ctx[:cpl_key_id], meta)
          sane_interval = inspect_mxf_duration_bounds(state, cpl_reel, asset, asset_id, intrinsic_duration, entry_point, duration, timing_valid, meta)

          if %w[MainPicture MainStereoscopicPicture].include?(asset.node_name)
            inspect_picture_asset(state, reel_ctx, asset, duration, sane_interval, media_result, meta)
          end

          audio_sampling_rate = nil
          if asset.node_name == 'MainSound'
            audio_sampling_rate = inspect_sound_asset(state, reel_ctx, asset_id, meta)
          end

          if meta['EssenceType'] == MStr::Timed_text
            subtitle_result = inspect_embedded_subtitle(asset_file, meta, state[:dict], {
              document_id: meta['AssetID'],
              descriptor_rate: asset_edit_rate,
              descriptor_namespace: meta['NamespaceName'],
              declared_resources: meta.select { |key, _value| TimedText::UUID.match?(key) },
              reel: reel_no,
              kind: asset.node_name,
              edit_rate: edit_rate,
              intrinsic: intrinsic_duration,
              entry_point: entry_point,
              duration: duration,
              pkl_id: state[:context][:pkl_id],
              pkl_asset_ids: state[:context][:pkl_asset_ids],
              resource_dict: state[:context][:resource_dict],
              caption_track: asset_ctx[:caption_track]
            }.merge(reel_ctx[:subtitle_picture]))
            subtitle_result.merge!(reel: reel_no, asset_id: asset_id)
            failed = record_subtitle_findings(subtitle_result, "#{cpl_reel}: SMPTE timed text #{asset_id}", errors, hints, inspection_run, cpl_model)
            state[:cpl_errors] ||= failed
          end

          format_mxf_meta_report(asset, meta, asset_edit_rate, audio_sampling_rate)
        end

        def inspect_picture_rates_and_aspect(state, reel_ctx, asset_ctx, meta)
          asset = asset_ctx[:asset]
          asset_id = asset_ctx[:asset_id]
          asset_ns = asset_ctx[:asset_ns]
          cpl_reel = reel_ctx[:cpl_reel]
          cpl_model = state[:cpl_model]
          inspection_run = state[:inspection_run]

          PictureRates.findings(meta, composition_type: state[:cpl_type],
            stereoscopic: asset.node_name == 'MainStereoscopicPicture').each do |severity, message|
            message = "#{cpl_reel}: #{asset.node_name} #{asset_id}: #{message}"
            (severity == :error ? state[:errors] : state[:hints]) << message
            state[:cpl_errors] = true if severity == :error
            if cpl_model
              inspection_run.add_check(cpl_model, :picture_rate, severity, message,
                { asset_id: asset_id, edit_rate: meta['EditRate'], sample_rate: meta['SampleRate'], essence: meta['EssenceType'] })
            end
          end

          aspect_node = asset.at_xpath("#{state[:cpl_ns_prefix]}:ScreenAspectRatio", asset_ns)
          if (aspect_finding = ScreenAspectRatio.finding(aspect_node, meta, composition_type: state[:cpl_type]))
            message = "#{cpl_reel}: #{asset.node_name} #{asset_id}: #{aspect_finding[:message]}"
            state[:hints] << message
            if cpl_model
              inspection_run.add_check(cpl_model, :screen_aspect_ratio, :hint, message,
                aspect_finding.merge(asset_id: asset_id, reel: reel_ctx[:reel_no]))
            end
          end

          frame_node = asset.at_xpath("#{state[:cpl_ns_prefix]}:FrameRate", asset_ns)
          return unless frame_node

          frame_rate = Timing.rate(frame_node.text)
          sample_rate = Timing.rate(meta['SampleRate'] || meta['EditRate'])
          return if frame_rate && sample_rate && frame_rate == sample_rate

          state[:errors] << "#{cpl_reel}: #{asset.node_name} FrameRate #{frame_node.text.inspect} does not match asset SampleRate #{meta['SampleRate'] || meta['EditRate']} ❌"
          state[:cpl_errors] = true
        end

        def inspect_mxf_encryption(state, cpl_reel, asset, asset_id, asset_file, cpl_key_id, meta)
          state[:observed_encrypted_assets] << asset_id if meta['EncryptedEssence'] == 'Yes'
          unless meta['EncryptedEssence']
            state[:errors] << "#{cpl_reel}: #{asset.node_name}: Could not read EncryptedEssence Yes/No in #{asset_file} ❌"
            state[:cpl_errors] = true
            return
          end
          return unless meta['EncryptedEssence'] == 'Yes'

          asset_key_id = meta['CryptographicKeyID']
          unless asset_key_id
            state[:errors] << "#{cpl_reel}: #{asset.node_name}: Could not read CryptographicKeyID in #{asset_file} ❌"
            state[:cpl_errors] = true
            return
          end

          if asset_key_id == cpl_key_id
            state[:referenced_assets_encrypted] << asset_id
          elsif cpl_key_id.nil?
            state[:errors] << "#{cpl_reel}: #{asset.node_name}: References encrypted asset but KeyId is [nil] ❌: #{asset_id}"
            state[:cpl_errors] = true
          else
            state[:errors] << "#{cpl_reel}: #{asset.node_name}: KeyId and CryptographicKeyID mismatch ❌: #{asset_id}: #{asset_file}"
            state[:cpl_errors] = true
          end
        end

        def inspect_mxf_duration_bounds(state, cpl_reel, asset, asset_id, intrinsic_duration, entry_point, duration, timing_valid, meta)
          sane = timing_valid
          errors = state[:errors]
          if intrinsic_duration - entry_point < duration
            errors << "#{cpl_reel}: Duration #{duration} in #{asset.node_name} does not compute ❌: IntrinsicDuration #{intrinsic_duration} - EntryPoint #{entry_point} < Duration #{duration}"
            sane = false
            state[:cpl_errors] = true
          end
          if entry_point >= intrinsic_duration
            exceed_frames = entry_point + 1 - intrinsic_duration
            errors << "#{cpl_reel}: EntryPoint #{entry_point} in #{asset.node_name} exceeds IntrinsicDuration #{intrinsic_duration} by #{amount('frame', exceed_frames)} ❌"
            sane = false
            state[:cpl_errors] = true
          end
          if intrinsic_duration != meta['ContainerDuration'].to_i
            errors << "#{cpl_reel}: IntrinsicDuration #{intrinsic_duration} in #{asset.node_name} does not match ContainerDuration #{meta['ContainerDuration'].nil? ? '[NaN]' : meta['ContainerDuration']} of asset #{asset_id} ❌"
            state[:cpl_errors] = true
            if meta['ContainerDuration'].to_i - entry_point < duration
              errors << "#{cpl_reel}: Duration #{duration} in #{asset.node_name} does not compute ❌: ContainerDuration #{meta['ContainerDuration']} of asset #{asset_id} - EntryPoint #{entry_point} < Duration #{duration}"
              sane = false
              state[:cpl_errors] = true
            end
          end
          sane
        end

        def inspect_picture_asset(state, reel_ctx, asset, duration, sane_interval, media_result, meta)
          cpl_reel = reel_ctx[:cpl_reel]
          reel_no = reel_ctx[:reel_no]
          errors = state[:errors]
          hints = state[:hints]

          if [MStr::Pictures, MStr::Stereoscopic_pictures].include?(meta['EssenceType'])
            observed = media_result&.dig(:data, :observed_decomposition_levels)
            declared = Timing.units(meta['DecompositionLevels'])
            if observed && !observed.empty?
              state[:reel_levels][reel_no] = [observed, 'observed']
            elsif declared
              state[:reel_levels][reel_no] = [[declared], 'MXF declaration']
              state[:reels_report] << "#{cpl_reel}: JPEG2000 decomposition levels #{declared} (MXF declaration; essence levels unavailable)"
            else
              hints << "#{cpl_reel}: JPEG2000 decomposition levels unavailable from essence and MXF metadata"
            end
          end

          width, height = meta['StoredWidth'], meta['StoredHeight']
          dimensions = "#{width}x#{height}"
          aspect_ratio = (width.to_f / height.to_f).round(3)
          bitrate_max_mbs = meta['Max BitRate'] ? meta['Max BitRate'].split(' ')[0].to_f : nil
          bitrate_avg_mbs = meta['Average BitRate'] ? meta['Average BitRate'].split(' ')[0].to_f : nil

          unless [1.896, 1.85, 2.387].include?(aspect_ratio)
            moniker = aspect_ratio == 1.778 ? '16:9' : aspect_ratio.to_s
            hints << "#{cpl_reel}: #{asset.node_name} has non-DCI aspect ratio #{aspect_ratio} (#{dimensions}, #{moniker}): Playback with proper non-standard masking recommended"
          end
          state[:picture_aspect_ratios] << aspect_ratio

          dimensions_moniker = case dimensions
          when '1998x1080', '2048x858', '2048x1080' then '2K'
          when '3996x2160', '4096x1716', '4096x2160' then '4K'
          when '1920x1080', '3840x2160'
            label = dimensions == '1920x1080' ? 'HD' : 'UHD'
            hints << "#{cpl_reel}: #{asset.node_name} has non-DCI pixel dimensions (#{dimensions}, #{label})"
            label
          else
            errors << "#{cpl_reel}: #{asset.node_name} has non-DCI pixel dimensions (#{dimensions})"
            state[:cpl_errors] = true
            dimensions
          end
          state[:picture_resolutions] << dimensions_moniker

          if [MStr::Pictures, MStr::Stereoscopic_pictures].include?(meta['EssenceType'])
            policy, reason = Jpeg2000Headers.size_policy(meta, Jpeg2000Headers.codestream_rate(meta))
            limit = Jpeg2000Headers.peak_limit(policy)
            prefix = "#{cpl_reel}: #{asset.node_name} bitrate maximum #{meta['Max BitRate']}"
            if limit && bitrate_max_mbs && bitrate_max_mbs > limit
              errors << "#{prefix} exceeds #{policy == :phfr ? 'ISDCF P-HFR' : 'cinema profile'} maximum (#{limit} Mb/s) ❌"
              state[:cpl_errors] = true
            elsif !limit && bitrate_max_mbs && bitrate_max_mbs > PictureBitrateMaxDCI
              hints << "#{prefix} exceeds the ordinary cinema budget; applicable limit unchecked: #{reason}"
            elsif policy == :cinema && bitrate_max_mbs && bitrate_max_mbs > PictureBitrateMaxDCISafe
              hints << "#{prefix} exceeds suggested safe maximum #{PictureBitrateMaxDCISafe} Mb/s"
            end
            if policy == :cinema && bitrate_avg_mbs && bitrate_avg_mbs > PictureBitrateMaxDCISafe
              hints << "#{cpl_reel}: #{asset.node_name} bitrate average #{meta['Average BitRate']} exceeds suggested safe average #{PictureBitrateMaxDCISafe} Mb/s"
            end
          end

          return unless sane_interval

          state[:picture_bitrates_max] << bitrate_max_mbs
          state[:picture_bitrates_avg] << { duration: duration, picture_bitrate_avg_mbs: bitrate_avg_mbs }
        end

        def inspect_sound_asset(state, reel_ctx, asset_id, meta)
          cpl_reel = reel_ctx[:cpl_reel]
          errors = state[:errors]

          state[:sound_tracks] << {
            asset_id: asset_id,
            reel: reel_ctx[:reel_no],
            essence: meta['EssenceType'],
            channels: meta['ChannelCount'],
            sample_rate: meta['AudioSamplingRate'],
            bits: meta['QuantizationBits'],
            channel_format: meta['ChannelFormat'],
            encrypted: meta['EncryptedEssence']
          }

          if meta['ChannelFormat']
            state[:sound_channel_formats] << meta['ChannelFormat'].to_i
          else
            state[:sound_channel_formats] << nil
            errors << "#{cpl_reel}: Expected to read sound ChannelFormat but got nil ❌"
            state[:cpl_errors] = true
          end

          audio_sampling_rate = meta['AudioSamplingRate']
          if audio_sampling_rate != '48000/1' && audio_sampling_rate != '96000/1'
            errors << "#{cpl_reel}: MainSound sampling rate #{audio_sampling_rate} Hz. Expected 48 kHz or 96 kHz ❌"
            state[:cpl_errors] = true
          end

          audio_quantization_bits = meta['QuantizationBits'].to_i
          if audio_quantization_bits != 24
            errors << "#{cpl_reel}: MainSound quantization #{audio_quantization_bits} bps. Expected 24 bps ❌"
            state[:cpl_errors] = true
          end

          audio_channel_count = meta['ChannelCount'].to_i
          AudioChannels.findings(meta).each do |severity, message|
            (severity == :error ? errors : state[:hints]) << "#{cpl_reel}: #{message}"
            state[:cpl_errors] = true if severity == :error
            state[:inspection_run].add_check(state[:cpl_model], :audio_channels, severity, "#{cpl_reel}: #{message}") if state[:cpl_model]
          end
          state[:sound_channel_counts] << audio_channel_count.to_s

          audio_block_align = meta['BlockAlign'].to_i
          if audio_block_align != audio_channel_count * 3
            errors << "#{cpl_reel}: MainSound has unexpected BlockAlign value #{audio_block_align} ❌: Expected #{audio_channel_count * 3}: Check audio source"
            state[:cpl_errors] = true
          end

          audio_sampling_rate
        end

        def format_mxf_meta_report(asset, meta, asset_edit_rate, audio_sampling_rate)
          parts = [
            meta['Label Set Type'] || "Label Set Type:#{MStr::AssetTypeUnknown}",
            Timing.format_units(meta['ContainerDuration'], asset_edit_rate),
            meta['EncryptedEssence'] ? (meta['EncryptedEssence'] == 'Yes' ? 'encrypted' : 'plaintext') : "Encrypted:#{MStr::AssetTypeUnknown}"
          ]
          if asset.node_name =~ /Picture/
            parts << "#{(meta['StoredWidth'] || "StoredWidth:#{MStr::AssetTypeUnknown}")}x#{(meta['StoredHeight'] || "StoredHeight:#{MStr::AssetTypeUnknown}")}"
            parts << (meta['Average BitRate'] ? "avg #{meta['Average BitRate']}" : 'avg [NaN Mb/s]')
            parts << (meta['Max BitRate'] ? "max #{meta['Max BitRate']}" : 'max [NaN Mb/s]')
          end
          if asset.node_name =~ /Sound/
            rate_label = { '48000/1' => '48kHz', '96000/1' => '96kHz' }.fetch(audio_sampling_rate, audio_sampling_rate)
            parts << "#{meta['ChannelCount']}ch #{rate_label} #{meta['QuantizationBits'] || "QuantizationBits:#{MStr::AssetTypeUnknown}"}bps"
          end
          parts << (meta['EssenceType'] || "EssenceType:#{MStr::AssetTypeUnknown}")
          parts.reject { |part| part.nil? || part.empty? }.join(', ')
        end

        def inspect_non_mxf_asset(state, reel_ctx, asset_ctx, asset_file)
          asset = asset_ctx[:asset]
          asset_id = asset_ctx[:asset_id]
          cpl_reel = reel_ctx[:cpl_reel]

          sub_xml, _errors, state[:cpl_errors] = get_xml_of_type('DCSubtitle', asset_file, state[:errors], state[:cpl_errors])
          if sub_xml
            state[:referenced_assets] << { asset_id => true }
            state[:referenced_assets_types] << MStr::AssetTypeInterop

            subtitle_result = inspect_subtitle_document(sub_xml, asset_file, state[:dict], {
              resource_root: state[:context].dig(:asset_roots, state[:dict][asset_id]),
              document_id: asset_id,
              reel: reel_ctx[:reel_no],
              kind: asset.node_name,
              edit_rate: asset_ctx[:edit_rate],
              intrinsic: asset_ctx[:intrinsic_duration],
              entry_point: asset_ctx[:entry_point],
              duration: asset_ctx[:duration],
              pkl_id: state[:context][:pkl_id],
              pkl_asset_ids: state[:context][:pkl_asset_ids],
              resource_dict: state[:context][:resource_dict],
              caption_track: asset_ctx[:caption_track]
            }.merge(reel_ctx[:subtitle_picture]), data: sub_xml.source_bytes)
            subtitle_result.merge!(reel: reel_ctx[:reel_no], asset_id: asset_id)
            failed = record_subtitle_findings(subtitle_result, "#{cpl_reel}: DCSubtitle #{asset_id}", state[:errors], state[:hints], state[:inspection_run], state[:cpl_model])
            state[:cpl_errors] ||= failed
            meta_report = "DCSubtitle, #{subtitle_result[:summary][:count]} subtitles; last TimeOut #{subtitle_result[:summary][:last_time_out]} s"
            [{ 'EssenceType' => MStr::Timed_text }, meta_report, asset_file]
          else
            state[:broken_assets] << asset_id
            state[:referenced_assets] << { asset_id => false }
            state[:referenced_assets_types] << MStr::AssetTypeUnknown
            state[:referenced_assets_encrypted_inferred] << asset_id if asset_ctx[:cpl_key_id]
            [nil, 'File found but not AS-DCP MXF ❌', asset_file]
          end
        end

        def check_essence_type_match(state, cpl_reel, node_name, meta)
          allowed = EXPECTED_ESSENCE_TYPES[node_name]
          return unless allowed
          return if allowed.include?(meta['EssenceType'])

          message = "Essence type mismatch ❌: Expected #{node_name}, got #{meta['EssenceType'] || '[nil]'}"
          state[:reels_report] << message
          state[:errors] << "#{cpl_reel}: #{message}"
          state[:cpl_errors] = true
        end

        def finalize_composition(state, composition_summaries)
          cpl_id = state[:cpl_id]
          report = state[:report]

          composition_summary = {
            cpl_id: cpl_id,
            content_title_text: state[:content_title_text].inspect
          }
          composition_summary[:context] = state[:context][:summary_context] if state[:context][:summary_context]

          composition_edit_rate = finalize_composition_timing(state, composition_summary)
          report.concat(state[:reels_report])

          assets_status_list = state[:referenced_assets].flat_map(&:values)
          composition_type = finalize_composition_type(state, composition_summary, assets_status_list)
          finalize_composition_encryption(state, composition_summary)
          finalize_composition_picture_and_sound(state, composition_summary)
          finalize_composition_markers(state, composition_edit_rate)
          finalize_composition_reel_completeness(state, composition_type, composition_edit_rate)
          finalize_composition_naming_and_audio(state, composition_summary, composition_edit_rate, composition_summaries)
          finalize_composition_status(state, assets_status_list, composition_type)

          composition_summary
        end

        def finalize_composition_timing(state, composition_summary)
          rates = state[:composition_edit_rates]
          if rates.compact.uniq.size > 1
            rate_list = rates.each_with_index.map { |rate, i| "Reel #{i + 1}: #{rate || '[invalid]'}" }.join(', ')
            state[:errors] << "CPL #{state[:cpl_id]}: EditRate mismatch across reels ❌: #{rate_list}"
            state[:cpl_errors] = true
          end
          composition_edit_rate = (rates.uniq.size == 1 && rates.first) ? rates.first : nil

          state[:reels_report] << 'Total duration:'
          if state[:timing_complete] && composition_edit_rate
            composition_summary[:duration] = Timing.format_units(state[:total_duration], composition_edit_rate)
            composition_summary[:edit_rate] = Timing.format_rate(composition_edit_rate)
          elsif state[:timing_complete]
            composition_summary[:duration] = "#{format('%.3f', state[:total_seconds])} s (multiple edit rates)"
          else
            composition_summary[:duration] = '[Duration does not compute] ❌'
          end
          if state[:timing_complete] && state[:total_seconds].positive?
            composition_summary[:duration_seconds] = state[:total_seconds].to_s
            composition_summary[:duration] += " (#{format('%.2f', state[:total_seconds] / 60)} min)"
          end
          state[:reels_report] << composition_summary[:duration]
          composition_edit_rate
        end

        def finalize_composition_type(state, composition_summary, assets_status_list)
          types = state[:referenced_assets_types]
          if types.uniq.size == 1 && assets_status_list.uniq == [true]
            composition_type = types.uniq.first
            composition_summary[:type] = composition_type
            return composition_type
          end

          composition_type = if types.include?(MStr::AssetTypeUnknown) || assets_status_list.include?(false)
            MStr::AssetTypeUndetermined
          else
            MStr::AssetTypeMixed
          end
          composition_summary[:type] = composition_type

          if state[:broken_assets].any? || state[:cpl_type] == MStr::AssetTypeSmpte
            state[:errors] << "CPL #{state[:cpl_id]}: Composition type ❌: #{composition_type}"
            state[:cpl_errors] = true
          elsif state[:cpl_type] == MStr::AssetTypeInterop
            state[:hints] << "CPL #{state[:cpl_id]}: Composition type: #{composition_type}"
          end
          composition_type
        end

        def finalize_composition_encryption(state, composition_summary)
          cpl_id = state[:cpl_id]
          accounting = state[:accounting]
          cpl_model = state[:cpl_model]
          inspection_run = state[:inspection_run]

          if state[:referenced_assets_encrypted].any? || state[:referenced_assets_encrypted_inferred].any?
            composition_summary[:crypto] = 'KDM required'
            if !accounting[:encrypted_cpl_ids] || !accounting[:encrypted_cpl_ids][cpl_id]
              @encrypted_compositions += 1
              accounting[:encrypted_cpl_ids][cpl_id] = true if accounting[:encrypted_cpl_ids]
            end
          else
            composition_summary[:crypto] = 'Plaintext'
          end

          if state[:cpl_ns] == MStr::Smpte_cpl &&
              state[:xml].xpath('//*[local-name()="Signature" and namespace-uri()="http://www.w3.org/2000/09/xmldsig#"]').empty? &&
              (state[:observed_encrypted_assets].any? || state[:composition_references].any? { |ref| ref[:key_id] })
            evidence = state[:observed_encrypted_assets].any? ? 'observed encrypted essence' : 'KeyId declarations (essence encryption not confirmed)'
            message = "CPL #{cpl_id}: Unsigned SMPTE CPL with #{evidence}. DCI DCSS 5.4.3.7 requires signing for encrypted essence. This CPL cannot satisfy a KDM ContentAuthenticator check; playback requirements depend on the intended KDM workflow. No KDM formulation inferred."
            state[:hints] << message
            state[:report] << message
            inspection_run.add_check(cpl_model, :unsigned_encrypted, :hint, message) if cpl_model
          end

          encrypted_for_authenticator = state[:composition_references].any? { |ref| ref[:key_id] } || state[:referenced_assets_encrypted].any?
          return unless encrypted_for_authenticator

          sig = state[:signature_result]
          authenticator = DcpInspect::Crypto::ContentAuthenticator.assess(sig&.crypto, encrypted: true, signed: !!sig&.signed?)
          message = "CPL #{cpl_id}: #{authenticator[:message]}"
          state[:report] << message
          if authenticator[:status] == :error
            state[:errors] << message
            state[:cpl_errors] = true
          end
          inspection_run.add_check(cpl_model, :dci_content_authenticator, authenticator[:status], message, authenticator) if cpl_model
        end

        def finalize_composition_picture_and_sound(state, composition_summary)
          cpl_id = state[:cpl_id]
          reels_count = state[:reels].size
          errors = state[:errors]

          stereo_flags = state[:is_stereoscopic].uniq
          if stereo_flags == [true]
            composition_summary[:spatiality] = '3D'
          elsif stereo_flags == [false]
            composition_summary[:spatiality] = '2D'
          elsif stereo_flags.size == 2
            composition_summary[:spatiality] = '2D/3D'
            errors << "CPL #{cpl_id}: #{state[:report].last}"
            state[:cpl_errors] = true
          end

          reel_levels = state[:reel_levels]
          if reel_levels.size > 1 && reel_levels.values.flat_map(&:first).uniq.size > 1
            details = reel_levels.map { |number, (levels, source)| "Reel #{number}: #{levels.join('/')} (#{source})" }
            errors << "CPL #{cpl_id}: Inconsistent JPEG2000 decomposition levels across the composition (#{details.join(', ')})"
            state[:cpl_errors] = true
          end

          ratios = state[:picture_aspect_ratios]
          if ratios.size == reels_count
            if ratios.uniq.size == 1
              info = DCI_ASPECT_RATIOS[ratios.first] || { abbrev: ratios.first.to_s, name: ratios.first.to_s }
              composition_summary[:aspect] = info[:name]
            else
              errors << "CPL #{cpl_id}: Found different asset aspect ratios: #{ratios.inspect} ❌"
              state[:cpl_errors] = true
            end
          else
            expected = reels_count - state[:supplemental_refs][:main_picture]
            if expected != ratios.size
              errors << "CPL #{cpl_id}: Expected to scrounge #{amount('aspect ratio', expected)} (#{amount('reel', reels_count)}) but got #{ratios.size} ❌"
              state[:cpl_errors] = true
            end
          end

          resolutions = state[:picture_resolutions]
          if resolutions.size == reels_count
            if resolutions.uniq.size == 1
              composition_summary[:resolution] = resolutions.first
            else
              errors << "CPL #{cpl_id}: Found different picture resolutions: #{resolutions.inspect} ❌"
              state[:cpl_errors] = true
            end
          else
            expected = reels_count - state[:supplemental_refs][:main_picture]
            if expected != resolutions.size
              errors << "CPL #{cpl_id}: Expected to scrounge #{amount('picture resolution', expected)} (#{amount('reel', reels_count)}) but got #{resolutions.size} ❌"
              state[:cpl_errors] = true
            end
          end

          bitrates = state[:picture_bitrates_avg]
          if bitrates.any? && !bitrates.flat_map(&:values).include?(nil)
            weighted = bitrates.sum { |w| w[:duration] * w[:picture_bitrate_avg_mbs] } / bitrates.sum { |w| w[:duration] }
            composition_summary[:picture_bitrate_avg] = "Avg #{weighted.round(2)} Mb/s"
          else
            composition_summary[:picture_bitrate_avg] = 'Picture bitrate unknown'
          end

          channel_formats = state[:sound_channel_formats]
          if channel_formats.uniq == [nil]
            errors << "CPL #{cpl_id}: Failed to read sound ChannelFormat values from sound essence. Should not happen"
            state[:cpl_errors] = true
          elsif channel_formats.uniq.size > 1
            detail = channel_formats.each_with_index.map { |v, i| "Reel #{i + 1}: #{v}" }.join(', ')
            errors << "CPL #{cpl_id}: Found inconsistent sound ChannelFormat values across the composition (#{detail}). Playback may fail"
            state[:cpl_errors] = true
          end

          channel_counts = state[:sound_channel_counts]
          if channel_counts.size == reels_count
            if channel_counts.uniq.size != 1
              errors << "CPL #{cpl_id}: Found different sound channel configurations: #{channel_counts.inspect}"
            end
          else
            expected = reels_count - state[:supplemental_refs][:main_sound]
            if expected != channel_counts.size
              errors << "CPL #{cpl_id}: Expected to scrounge #{amount('audio type', expected)} (#{amount('reel', reels_count)}) but got #{channel_counts.size} ❌"
              state[:cpl_errors] = true
            end
          end
        end

        def finalize_composition_markers(state, composition_edit_rate)
          cpl_id = state[:cpl_id]
          marker_result = DcpInspect::Inspection::Markers.inspect(state[:reels])
          marker_result[:errors].each do |message|
            state[:errors] << "CPL #{cpl_id}: #{message}"
            state[:cpl_errors] = true
          end
          marker_result[:records].each do |marker|
            pos = marker[:seconds] ? "composition position #{Timing.format_position(Rational(marker[:seconds]), composition_edit_rate)}" : 'outside playback window or timeline unavailable'
            state[:report] << "Marker #{marker[:label]}: reel #{marker[:reel]}, offset #{marker[:offset]}, #{pos}"
          end
          return unless state[:cpl_model] && (marker_result[:records].any? || marker_result[:errors].any?)

          state[:inspection_run].add_check(
            state[:cpl_model],
            :markers,
            marker_result[:errors].empty? ? :ok : :error,
            marker_result[:errors].empty? ? 'Composition markers checked' : marker_result[:errors].join('; '),
            { markers: marker_result[:records], edit_rate: composition_edit_rate&.to_s }
          )
        end

        def finalize_composition_reel_completeness(state, composition_type, composition_edit_rate)
          cpl_id = state[:cpl_id]
          refs = state[:reels_references]

          refs.each_with_index do |reel_refs, index|
            if reel_refs[:picture] && reel_refs[:sound]
              state[:reels_references_complete] << true
            else
              missing = []
              missing << 'MainPicture or MainStereoscopicPicture' unless reel_refs[:picture]
              missing << 'MainSound' unless reel_refs[:sound]
              line = "#{composition_type}: Reel #{index + 1}: Missing #{amount('reference', missing)} ❌: #{missing.join(', ')}"
              state[:reels_report] << line
              if composition_type == MStr::AssetTypeSmpte
                state[:errors] << "CPL #{cpl_id}: #{line}"
                state[:cpl_errors] = true
              else
                state[:hints] << "CPL #{cpl_id}: #{line}"
              end
              state[:reels_references_complete] << false
            end
          end

          if state[:cpl_ns] == MStr::Smpte_cpl
            without_sub = refs.each_index.reject { |i| refs[i][:subtitle] }.map { |i| (i + 1).to_s }
            if without_sub.any? && without_sub.size < refs.size
              state[:hints] << "CPL #{cpl_id}: MainSubtitle is not referenced in #{plural('Reel', without_sub)} #{without_sub.join(', ')}. SMPTE RDD 52:2020 8.3.1 (Bv2.1) requires MainSubtitle on all reels if present on any reel"
            end
          end

          if (caption_finding = OpenCaptions.finding(state[:main_subtitle_tracks], composition_edit_rate))
            message = "CPL #{cpl_id}: #{caption_finding[:message]}"
            state[:hints] << message
            state[:inspection_run].add_check(state[:cpl_model], :open_captions, :hint, message, caption_finding) if state[:cpl_model]
          end
        end

        def finalize_composition_naming_and_audio(state, composition_summary, composition_edit_rate, composition_summaries)
          cpl_id = state[:cpl_id]
          cpl_model = state[:cpl_model]
          inspection_run = state[:inspection_run]

          title_claims = DcpInspect::Inspection::ContentTitle.parse(state[:content_title_text])
          declaring_ids = state[:context][:pkl_asset_ids]
          external_ids = declaring_ids && state[:title_references].reject { |id| declaring_ids.include?(id) }
          title_findings = DcpInspect::Inspection::ContentTitle.compare(title_claims, {
            standard: state[:cpl_type],
            dimension: composition_summary[:spatiality],
            frame_rate: composition_edit_rate,
            resolution: composition_summary[:resolution],
            external_ids: external_ids,
            tracks: state[:reels_references].flat_map(&:keys)
          })
          title_findings.each { |message| state[:hints] << "CPL #{cpl_id}: #{message}" }
          if cpl_model && title_claims[:recognized]
            inspection_run.add_check(
              cpl_model,
              :naming,
              title_findings.empty? ? :info : :hint,
              title_findings.empty? ? 'ContentTitleText naming claims parsed; no comparable mismatch found' : title_findings.join('; '),
              { claims: title_claims, external_asset_ids: external_ids }
            )
          end

          measurement = nil
          if state[:options].audio_analysis
            measurement = with_dashboard_activity('Composition loudness', cpl_model) do
              composition_audio_measurement(state[:sound_windows], state[:timing_complete], state[:audio_stats])
            end
            audio_failed = record_composition_audio(measurement, cpl_id, state[:report], state[:errors], state[:hints], inspection_run, cpl_model)
            state[:cpl_errors] ||= audio_failed
          end

          content_kind = state[:content_kind]
          content_kind_scope = state[:content_kind_scope]
          composition_summary[:content_kind] = content_kind
          composition_summary[:content_kind_scope] = content_kind_scope&.value
          composition_summary[:kind_label] = "Kind: #{content_kind.empty? ? 'unknown' : content_kind}"
          if content_kind_scope && !state[:content_kind_scope_is_default]
            composition_summary[:kind_label] += " (scope #{content_kind_scope.value})"
          end

          composition_summary[:sound] = CompositionReporting.sound(state[:sound_tracks], state[:composition_references], state[:immersive_ids])
          composition_summary[:sound_label] = composition_summary[:sound][:text]
          if measurement && !measurement[:skipped] && !measurement[:error]
            composition_summary[:sound_label] += measurement[:silent] ? '; programme silent' : "; programme #{format('%.1f', measurement[:integrated_lufs])} LUFS"
          end
          composition_summary[:packages] = CompositionReporting.packages(cpl_model ? cpl_model.packing_lists : [])
          composition_summary[:package_label] = CompositionReporting.package_text(composition_summary[:packages])

          composition_summaries << composition_summary
          summary_line = composition_summary_oneliner(composition_summary)
          state[:report] << summary_line

          if state[:timing_complete] && composition_edit_rate && state[:iab_reference_frames].positive?
            coverage = state[:iab_reference_frames] == state[:total_duration] ? "all #{state[:total_duration]}" : "#{state[:iab_reference_frames]} of #{state[:total_duration]}"
            message = "CPL #{cpl_id}: IAB preambles: mono PCM reference signal format detected in #{coverage} composition frames (19.2 kHz, 16-bit)"
            reference = {
              frames: state[:iab_reference_frames],
              composition_frames: state[:total_duration],
              sample_rate: Iab::REFERENCE_RATE,
              bits: 16,
              channels: 1,
              text: message
            }
            composition_summary[:sound][:iab_reference] = reference
            state[:report] << message
            inspection_run.add_check(cpl_model, :iab_reference, :info, message, reference) if cpl_model
          end

          return unless cpl_model

          cpl_model.summary_details = composition_summary
          cpl_model.summary = summary_line.sub(/^CPL #{cpl_id}(?: \([^)]+\))?: Composition summary: /, '')
        end

        def finalize_composition_status(state, assets_status_list, composition_type)
          cpl_id = state[:cpl_id]
          cpl_model = state[:cpl_model]
          report = state[:report]
          errors = state[:errors]

          if assets_status_list.include?(false)
            if state[:broken_assets].any?
              report << "Composition incomplete ❌: Broken assets: #{state[:broken_assets].inspect}"
              cpl_model&.record_completeness(:incomplete, report.last)
              errors << "CPL #{cpl_id}: Composition incomplete ❌"
              state[:cpl_errors] = true
            else
              report << "Composition assets unavailable in selected inspection context"
              cpl_model&.record_completeness(:external, report.last)
              state[:hints] << "CPL #{cpl_id}: #{state[:cpl_file]}: Composition assets unavailable in selected inspection context"
            end
          elsif state[:reels_references_complete].include?(false)
            incomplete_reels = state[:reels_references_complete].each_index.select { |i| !state[:reels_references_complete][i] }.map { |i| (i + 1).to_s }
            if composition_type == MStr::AssetTypeSmpte
              report << "Composition incomplete ❌: SMPTE reels require both MainPicture or MainStereoscopicPicture and MainSound: #{plural('Reel', incomplete_reels)} #{incomplete_reels.join(', ')} incomplete"
              cpl_model&.record_completeness(:incomplete, report.last)
              errors << "CPL #{cpl_id}: #{report.last}"
              state[:cpl_errors] = true
            else
              report << "Composition warning: Reference both MainPicture or MainStereoscopicPicture and MainSound in reels in order to avoid playback issues in the field: See #{plural('reel', incomplete_reels)} #{incomplete_reels.join(', ')}"
              cpl_model&.record_completeness(:warning, report.last)
              state[:hints] << "CPL #{cpl_id}: #{report.last}"
            end
          else
            report << 'Composition complete ✅'
            cpl_model&.record_completeness(:complete, report.last)
          end

          state[:cpl_errors] ||= state[:findings].errors_since?(state[:initial_error_count])
          if state[:cpl_errors]
            report << "There were errors ❌. See CPL #{cpl_id} errors #{error_output}"
          end

          return unless cpl_model

          message = if state[:cpl_errors]
            reasons = state[:findings].errors_from(state[:initial_error_count])
            reasons.empty? ? 'Composition validation failed; see diagnostics' : "Composition validation failed: #{reasons.join('; ')}"
          else
            cpl_model.complete
          end
          state[:inspection_run].add_check(cpl_model, :composition, state[:cpl_errors] ? :error : :ok, message)
        end
      end
    end
  end
end
