# frozen_string_literal: true
require_relative 'iab'
require_relative 'jpeg2000_headers'

module DcpInspect
  module Inspection
    class Runtime
      module MediaInspection
        def inspect_media_headers(path, meta)
          kind = case meta['EssenceType']
          when MStr::Pictures, MStr::Stereoscopic_pictures then :jpeg2000
          when MStr::Atmos then :iab
          end
          return nil unless kind
          if kind == :jpeg2000 && options.j2k_headers == false
            return { kind: kind, skipped: 'J2K header inspection skipped by request (--nj)' }
          end
          @media_inspections ||= {}
          @media_inspections[path] ||= begin
            if meta['EncryptedEssence'] == 'Yes'
              { kind: kind, skipped: 'Encrypted essence: media headers/frames not inspected without a key' }
            else
              @logger.info "Inspecting #{kind == :iab ? 'IAB/Atmos metadata' : 'JPEG2000 headers'}: #{File.basename(path)}"
              progress = lambda do |frame|
                @logger.cr "#{kind}: #{frame} #{kind == :iab ? 'frames' : 'codestreams'} checked" if (frame % 1000).zero?
              end
              if kind == :iab
                data = Iab.inspect_track(path, meta, &progress)
                # Cache the per-frame flags locally, export only composition counts.
                flags = data.delete(:reference_frames)
                { kind: kind, data: data, reference_frames: flags }
              else
                { kind: kind, data: Jpeg2000Headers.inspect_track(path, meta, &progress) }
              end
            end
          end
        end

        def media_header_report(result)
          return result[:skipped] if result[:skipped]
          data = result[:data]
          if result[:kind] == :iab
            range = ->(key) do
              value = data[key]
              value ? (value[:min] == value[:max] ? value[:min].to_s : "#{value[:min]}–#{value[:max]}") : 'unknown'
            end
            "IAB/Atmos: #{data[:parsed_frames]}/#{data[:frames]} frames parsed; beds #{range.call(:beds)}, object definitions #{range.call(:objects)} per frame; top-level beds #{range.call(:top_level_beds)}, objects #{range.call(:top_level_objects)}. #{data[:scope]}"
          else
            "JPEG2000: #{data[:checked]}/#{data[:codestreams]} codestream headers checked. #{data[:scope]}"
          end
        end

        # A finding position is the 1-based codestream (JPEG2000) or frame (IAB) of
        # the track file. timeline places it in the composition: the edit unit,
        # counted from the asset's EntryPoint, after the reels played before it
        # (SMPTE ST 429-7, CPL EntryPoint and Duration). Stereoscopic track files
        # carry two codestreams per edit unit (SMPTE ST 429-10). Positions outside
        # EntryPoint/Duration are in the file but not played by this CPL.
        def media_finding_position(at, timeline)
          return at.to_s unless timeline && at.positive?
          unit = (at - 1) / timeline[:per_unit] - timeline[:entry]
          return "#{at} outside EntryPoint/Duration" unless unit.between?(0, timeline[:duration] - 1)
          "#{at} at composition #{Timing.format_position(timeline[:start] + unit / timeline[:rate], timeline[:rate])}"
        end

        def record_media_headers(result, prefix, errors, hints, report, inspection_run, cpl_model, timeline = nil)
          return false unless result
          summary = media_header_report(result)
          report << "#{prefix}: #{summary}"
          if result[:skipped]
            hints << "#{prefix}: #{summary}"
            status = :skipped
          else
            data = result[:data]
            noun = result[:kind] == :iab ? 'frame' : 'codestream'
            data[:errors].each do |finding|
              measurement = finding[:max_bytes] ? "; largest #{finding[:max_bytes]} bytes" : ''
              measurement += ", #{finding[:max_bytes] - finding[:limit_bytes]} bytes over" if finding[:limit_bytes]
              first, last = finding[:first_frame] || finding[:first_codestream], finding[:last_frame] || finding[:last_codestream]
              span = first ? "; first MXF #{noun} #{media_finding_position(first, timeline)}" : ''
              span += ", last #{media_finding_position(last, timeline)}" if last && last != first
              errors << "#{prefix}: #{result[:kind]}: #{finding[:message]}#{measurement} (#{finding[:count]}x#{span})"
            end
            partial = data[:unknown_elements]&.any? || data[:unchecked_overrides]&.any?
            hints << "#{prefix}: #{result[:kind]} contains elements/overrides outside this inspection's coverage" if partial
            if data[:unchecked_size_limits]&.any?
              hints << "#{prefix}: J2K cinema byte limits unchecked: #{data[:unchecked_size_limits].join('; ')}"
              partial = true
            end
            if data[:unchecked_descriptor_fields]&.any?
              hints << "#{prefix}: MXF JPEG2000 descriptor/essence comparison unchecked for fields not exposed by metadata inspection: #{data[:unchecked_descriptor_fields].join(', ')}"
              partial = true
            end
            status = data[:errors].any? ? :error : partial ? :hint : :ok
          end
          inspection_run.add_check(cpl_model, result[:kind], status, "#{prefix}: #{summary}", result.except(:reference_frames).merge(summary: summary)) if cpl_model
          status == :error
        end
      end
    end
  end
end
