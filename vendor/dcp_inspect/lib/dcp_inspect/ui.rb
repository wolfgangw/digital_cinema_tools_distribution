# frozen_string_literal: true

require "io/console"
require "set"
require_relative "inspection/timing"
require_relative "ui/compositions"

module DcpInspect
  module UI
    DCP_OK = 0
    APP_NAME = 'dcp_inspect'
    APP_VERSION = "v#{DcpInspect::VERSION}"
    RUBY_VERSION_PLATFORM = [RUBY_ENGINE, RUBY_VERSION, RUBY_PLATFORM].join(' ')
    AssetMap = DcpInspect::Model::AssetMap
    PackingList = DcpInspect::Model::PackingList
    CompositionPlaylist = DcpInspect::Model::CompositionPlaylist
    ReelAsset = DcpInspect::Model::ReelAsset
    DcpAsset = DcpInspect::Model::DcpAsset

    class DLogger
      attr_reader :is_quiet, :prints_dev, :prints_errors, :prints_hints, :prints_siginfo, :prints_info, :prints_debug, :prints_cr, :prints_cpl, :writes_logfile, :logfile, :writes_autolog
      def initialize( prefix, options, io = $stdout )
        @prefix = prefix
        @io = io
        if options.respond_to?(:logfile)
          @logfile = options.logfile
          @writes_logfile = true if @logfile
          @writes_autolog = true if options.logfile_autolog
          @full_log = [] if @logfile || @writes_autolog || options.logfile_append
        end

        @dev, @errors, @hints, @siginfo, @info, @debug, @cr, @cpl = [ false, false, false, false, false, false, false, false ]
        options.verbosity.each do |cutout|
          case cutout
          when 'quiet'   then @is_quiet = true; break
          when 'debug'   then @dev, @errors, @hints, @siginfo, @info, @debug, @cr, @cpl = [ false, true, true, true, true, true, true, true ]; @is_quiet = false; break
          when 'dev'     then @dev, @errors, @hints, @siginfo, @info, @debug, @cr, @cpl = [ true, true, true, true, true, true, true, true ]; @is_quiet = false; break
          when 'errors'  then @errors = true
          when 'hints'   then @hints = true
          when 'siginfo' then @siginfo = true
          when 'info'    then @info = true
          when 'cpl'     then @cpl = true
          when 'trace_func'
            @dev, @errors, @hints, @siginfo, @info, @debug, @cr, @cpl = [ true, false, false, false, false, false, false, false ]; @is_quiet = false
            set_trace_func proc { |event, file, line, id, binding, classname|
              printf "%8s %s:%-2d %10s %8s\n", event, file, line, id, classname
            }
          end
        end

        @prints_dev, @prints_errors, @prints_hints, @prints_siginfo, @prints_info, @prints_debug, @prints_cr, @prints_cpl = @dev, @errors, @hints, @siginfo, @info, @debug, @cr, @cpl
        @color = Hash.new
        @color[ :dev ] = '32' # green
      end
      def dev( text )
        if @dev then outbound_colored( text, @color[ :dev ] ) end
      end
      def errors( text )
        if @errors then outbound( text ) end
      end
      def hints( text )
        if @hints then outbound( text ) end
      end
      def siginfo( text )
        if @siginfo then outbound( text ) end
      end
      def info( text )
        if @info then outbound( text ) end
      end
      def debug( text )
        if @debug then outbound( text ) end
      end
      def cpl( text )
        if @cpl then outbound( text ) end
      end
      def cr( text )
        # don't go to @full_log here
        carriage_return( text ) if @cr
      end
      def outbound( text )
        @io.printf "%s %s\n", @prefix, text
        @full_log << text if @full_log
      end
      def outbound_colored( text, color )
        @io.printf "%s %s\n", @prefix, colored( text, color )
      end
      def colored( text, color )
        "\033[#{ color }m#{ text }\033[0m"
      end
      def to_console( text ) @io.printf "%s %s\n", @prefix, text end
      def carriage_return( text ) @io.printf "%s %s\r", @prefix, text end
      def full_log_blob
        @full_log.join( "\n" ) + "\n"
      end
    end


    module TFSColor
      RESET = "\033[0m"
      COLORS = {
        :border => '38;5;244',
        :muted => '38;5;245',
        :title => '38;5;81',
        :ok => '38;5;76',
        :warn => '38;5;214',
        :error => '38;5;203',
        :info => '38;5;117',
        :accent => '38;5;45',
        :dim => '2',
        :reverse => '7'
      }

      def colorize( text, role )
        return text unless @color_enabled
        code = COLORS[ role ]
        return text unless code

        "\033[#{ code }m#{ text }#{ RESET }"
      end
    end


    class TFSRenderer
      include TFSColor
      include DcpInspect::Support::TimeFormatting
      include Compositions

      ANSI_RE = /\e\[[0-9;?]*[ -\/]*[@-~]/

      FILTERS = { 'a' => :all, 'e' => :error, 'h' => :hint, 'i' => :info, 's' => :siginfo }.freeze
      NOW_HEIGHT = 5

      attr_reader :active
      attr_writer :asdcplib_version

      def initialize( options )
        @options = options
        @run = nil
        @root_path = nil
        @active = false
        @color_enabled = STDOUT.tty? && ! ENV[ 'NO_COLOR' ]
        @started_at = Time.now
        @finished_at = nil
        @exit_code = nil
        @phase = 'Starting'
        @activity = 'Preparing inspection'
        @progress = nil
        @hash_progress = nil
        @audio_progress = nil
        @current_hash_asset = nil
        @current_subject = nil
        @diagnostics = []
        @filter = :all
        @result_paths = []
        @summary = []
        @last_frame = []
        @last_size = nil
        @last_render_at = Time.at( 0 )
        @render_interval = 0.08
        @render_mutex = Mutex.new
        @focusable_panels = [ :package_tree, :compositions, :findings ]
        @focused_panel_index = 0
        @maximized = false
        @layout_size = nil
        @layout_priority = nil
        @panel_scroll_offsets = Hash.new( 0 )
        @panel_cursor_rows = {}
        @panel_selected_rows = Hash.new( 0 )
        @panel_row_actions = Hash.new { |hash, key| hash[ key ] = [] }
        @collapsed_assetmaps = {}
        @closed_sections = {}
        @expanded = Hash.new { |hash, panel| hash[panel] = {} }
        @confirm_quit = false
        @cancel_requested = false
        @quit_requested = false
        @input_closed = false
        @input_thread = nil
      end

      def start
        return unless STDOUT.tty?

        @active = true
        STDOUT.write "\033[?1049h\033[?25l\033[2J\033[H"
        start_input_thread
        render( true )
      end

      def stop
        return unless @active

        @active = false
        stop_input_thread
        STDOUT.write "\033[?25h\033[?1049l"
        STDOUT.flush
      end

      def attach_run( run, root_path = nil )
        @run = run
        @events_seen = 0
        @failed_checks = []
        @info_checks = []
        @skipped_checks = 0
        @finding_context = nil
        @root_path = root_path || run.root_path
        run.renderer = self if run.respond_to?( :renderer= )
        @phase = 'Discovery'
        @activity = "Searching AssetMaps at #{ @root_path }"
        render( true )
      end

      def model_event( event )
        @current_subject = event.subject
        case event.kind
        when :assetmap
          @phase = 'Discovery'
        when :packing_list
          @phase = 'PackingList'
        when :composition, :reel_asset
          @phase = 'Composition'
        when :asset
          if event.subject.respond_to?( :hash_status ) && event.subject.hash_status == 'checking'
            @phase = 'Hash checks'
            @hash_progress = nil unless @current_hash_asset == event.subject
            @current_hash_asset = event.subject
            @activity = "Hashing asset #{ short_id( event.subject.id ) }"
          end
        when :check
          @phase = check_phase( event.data[ :kind ] )
          clear_current_hash_asset( event.subject )
        end
        # A reel of small PNGs can start thousands of checks per second.
        render
      end

      # A long media pass runs before its check event is emitted. Scope focus
      # and progress to that pass, including failures and interruptions.
      def during(phase, subject)
        @current_subject = subject
        @phase = phase
        @activity = phase
        @progress = @audio_progress = nil
        render
        yield
      ensure
        @progress = @audio_progress = nil
        @activity = @phase = 'Composition'
      end

      def activity( text )
        clean = clean_text( text ).strip
        return if clean.empty?

        @activity = clean
        @phase = activity_phase( clean ) || @phase
        if clean =~ /Audio analysis: Done/
          @audio_progress = nil
          @progress = nil
        end
        render
      end

      def progress( text )
        clean = clean_text( text ).strip
        return if clean.empty?

        @progress = clean
        @hash_progress = parse_hash_progress( clean ) || @hash_progress
        @audio_progress = parse_audio_progress(clean)
        render
      end

      def report_hash_progress(percent:, eta:, elapsed:)
        @hash_progress = {
          percent: percent.to_i.clamp(0, 100),
          eta: eta.to_s,
          elapsed: elapsed.to_s
        }
        render
      end

      def report_audio_progress(label:, percent:, current:, total:)
        @audio_progress = {
          label: label.to_s,
          percent: percent.to_i.clamp(0, 100),
          current: format_duration_short(current),
          total: format_duration_short(total)
        }
        render
      end

      def diagnostic( level, text )
        # Inspection findings are authoritative when attached. Logging the same
        # error during a check and again in the final report must not count twice.
        return render if @inspection_findings && @inspection_findings.key?( level )

        clean = clean_text( text ).strip
        return if clean.empty?

        @diagnostics << { :level => level, :text => clean, :time => Time.now }
        render
      end

      def track_findings(findings = nil, errors: nil, hints: nil, siginfo: nil)
        # Keep the live arrays: the engine appends to these throughout inspection,
        # independently of verbosity or whether a diagnostic was logged yet.
        if findings
          @findings_collector = findings
          @inspection_findings = { :error => findings.errors, :hint => findings.hints, :siginfo => findings.siginfo }
        else
          @findings_collector = nil
          @inspection_findings = { :error => errors, :hint => hints, :siginfo => siginfo }
        end
        render
      end

      def result_path(label, path)
        @result_paths << "#{label}  #{File.expand_path(path)}"
      end

      def final_summary( info )
        @summary = Array(info).reject { |line| line.start_with?('Hash value: OK:') }.map { |line| clean_text(line).strip }.reject { |line| line.empty? }
        render( true )
      end

      def finish( exit_code )
        @confirm_quit = false
        @exit_code = exit_code
        @finished_at = Time.now
        @current_subject = @current_hash_asset = nil
        @phase = exit_code == DCP_OK ? 'Complete' : 'Complete with findings'
        @activity = exit_code == DCP_OK ? 'Inspection complete' : 'Inspection complete; review findings'
        render( true )
      end

      def wait_for_quit
        return unless @active
        return unless STDIN.tty?

        render( true )
        sleep 0.05 until @quit_requested || @input_closed || ! @active
      end

      def build_frame(size = console_size)
        height, terminal_width = size
        height = [ height, 1 ].max
        width = [ terminal_width - 1, 1 ].max
        return compact_frame(height, width) if @maximized || height < (@finished_at ? 14 : 21) || width < 50

        lines = header_lines(width)
        lines.concat now_panel(width) unless @finished_at
        contents = [structure_lines(nil, width - 2), composition_lines(nil, width - 2), findings_lines(width - 2)]
        heights = panel_heights(height - lines.size - 1, width, contents)
        @focusable_panels.each_with_index do |key, index|
          lines.concat panel(panel_name(key), contents[index], width, heights[index], key)
        end
        lines << footer(width)
        lines.map { |line| fit_line(line, width) }
      end

      private

      def panel_name(key)
        { package_tree: 'Package Tree', compositions: 'Compositions', findings: findings_title }.fetch(key)
      end

      def footer(width)
        action = focused_panel == :findings ? 'a: all  e: errors  h: hints  i: info  s: signatures' : 'Enter: expand/collapse'
        short_action = focused_panel == :findings ? 'a/e/h/i/s' : 'Enter'
        zoom = @maximized ? 'Space: restore' : 'Space: maximize'
        quit = @finished_at ? 'q: leave' : 'q: quit inspection'
        ["Tab: panel  Shift-Tab: back  ↑↓ PgUp/PgDn  #{action}  #{zoom}  #{quit}",
         "Tab: panel  ↑↓  #{action}  #{zoom}  #{quit}",
         "Tab: panel  ↑↓  #{short_action}  #{zoom}  q: quit",
         "Tab  ↑↓  #{short_action}  Space  q",
         'Tab  ↑↓  q: quit'].find { |text| display_width(text) <= width } || 'Tab q'
      end

      # Use the same single-panel view for small terminals and Space.
      def compact_frame(height, width)
        return [fit_line('Enlarge terminal (3 rows minimum)', width)] * height if height < 3

        title = "#{panel_name(focused_panel)} (#{@focused_panel_index + 1}/3)"
        title += '  [maximized]' if @maximized
        lines = [fit_line(title, width)]
        if height >= 6
          activity = if @finished_at
            "#{exit_label}  #{focused_panel == :findings ? @phase : findings_status_line}"
          elsif @current_hash_asset
            hash_progress_line(@current_hash_asset, width)
          elsif @audio_progress
            audio_progress_tfs_line(width, @audio_progress)
          else
            "#{@phase}  #{@progress || @activity}"
          end
          lines << fit_line(activity, width)
        end
        available = height - lines.size - 1
        # Keep wrapping identical to the bordered view when maximizing.
        inner = @maximized && width >= 50 ? width - 2 : width
        content = case focused_panel
        when :package_tree then structure_lines(available, inner)
        when :compositions then composition_lines(available, inner)
        else findings_lines(inner)
        end
        sync_findings_selection
        offset = panel_scroll_offset(focused_panel, content.size, available)
        if content.size > available
          lines[0] = fit_line("#{title}  #{offset + 1}–#{offset + available}/#{content.size}", width)
        end
        lines.concat fit_lines(content, width, available, offset)
        lines << fit_line('', width) while lines.size < height - 1
        lines << fit_line(footer(width), width)
        lines
      end

      def safe_frame_width
        [ console_size[ 1 ] - 1, 1 ].max
      end

      # Keep boundaries fixed across incoming events, filter changes and Tab.
      # Completion releases the Now rows. Enter explicitly requests a reflow.
      def panel_heights(body_height, width, contents)
        size = [body_height, width, @finished_at]
        return @panel_heights if @layout_size == size

        @panel_heights = if !@finished_at && !@layout_priority
          # Discovery starts with empty trees. Reserve space for all three.
          rows, extra = body_height.divmod(3)
          [rows, rows + extra / 2, rows + (extra + 1) / 2]
        else
          vertical_panel_heights(body_height, contents.map(&:size), @layout_priority)
        end
        @layout_size = size
        @panel_heights
      end

      def vertical_panel_heights(body_height, sizes, priority)
        # An empty live panel can still fill up. After completion a single
        # row is enough for a collapsed package or an empty composition list.
        heights = @finished_at ? [3, 3, 3] : [4, 4, 4]
        order = [2, priority, 0, 1].compact
        remaining = body_height - heights.sum
        while remaining.positive?
          order = order.select { |index| heights[index] - 2 < sizes[index] }
          break if order.empty?

          order.each do |index|
            next if heights[index] - 2 >= sizes[index]

            heights[index] += 1
            remaining -= 1
            break if remaining.zero?
          end
        end
        heights[2] += remaining
        heights
      end

      def start_input_thread
        @input_io = IO.console || STDIN
        return unless @input_io && @input_io.tty?
        return if @input_thread

        @input_thread = Thread.new do
          begin
            if @input_io.respond_to?( :cbreak )
              @input_io.cbreak { input_loop }
            else
              @input_io.raw { input_loop }
            end
          rescue IOError, SystemCallError
            @input_closed = true
          end
          @input_closed = true
        end
      end

      def input_loop
        while @active
          ready = IO.select( [ @input_io ], nil, nil, 0.1 )
          render( true ) if @last_size != console_size
          next unless ready

          key = @input_io.read_nonblock( 1, :exception => false )
          next if key.nil? || key == :wait_readable

          handle_keypress( key )
        end
      end

      def stop_input_thread
        return unless @input_thread

        @input_thread.kill
        @input_thread.join
        @input_thread = nil
      end

      def handle_keypress( key )
        if @confirm_quit
          case key
          when 'y', 'Y'
            @confirm_quit = false
            unless @cancel_requested
              @cancel_requested = true
              Process.kill('INT', Process.pid)
            end
          when 'n', 'N', "\r", "\n", "\e", 'q', 'Q'
            @confirm_quit = false
            render(true)
          when "\u0003"
            Process.kill('INT', Process.pid)
          end
          return
        end
        case key
        when ' '
          if @maximized
            @panel_scroll_offsets[:findings] = @restore_findings_offset if @restore_findings_offset
          else
            @restore_findings_offset = @panel_scroll_offsets[:findings]
          end
          @maximized = !@maximized
          render(true)
        when *FILTERS.keys
          @restore_findings_offset = nil
          @filter = FILTERS.fetch(key)
          @focused_panel_index = @focusable_panels.index(:findings)
          @panel_scroll_offsets[:findings] = 0
          render(true)
        when "\t"
          focus_next_panel
        when "\r", "\n"
          if focused_panel == :package_tree
            toggle_selected_package_or_assetmap
          elsif focused_panel == :compositions
            toggle_selected_composition
          end
        when 'q', 'Q'
          if @finished_at
            @quit_requested = true
          elsif !@cancel_requested
            @confirm_quit = true
            render(true)
          end
        when "\u0003"
          Process.kill( 'INT', Process.pid )
        when "\e"
          handle_escape_sequence
        end
      end

      def handle_escape_sequence
        return unless @input_io && @input_io.tty?

        sequence = +''
        begin
          while ( ready = IO.select( [ @input_io ], nil, nil, 0.01 ) )
            chunk = @input_io.read_nonblock( 1, :exception => false )
            break if chunk.nil? || chunk == :wait_readable

            sequence << chunk
            break if sequence.match?( /\A\[[0-9;]*[A-Za-z~]\z/ ) || sequence.size >= 8
          end
        rescue IO::WaitReadable, EOFError
        end
        case sequence
        when '[Z'
          focus_previous_panel
        when '[A'
          navigate_focused_panel( -1 )
        when '[B'
          navigate_focused_panel( 1 )
        when '[5', '[5~'
          navigate_focused_panel( -5 )
        when '[6', '[6~'
          navigate_focused_panel( 5 )
        end
      end

      def focus_next_panel
        @focused_panel_index = ( @focused_panel_index + 1 ) % @focusable_panels.size
        render( true )
      end

      def focus_previous_panel
        @focused_panel_index = ( @focused_panel_index - 1 ) % @focusable_panels.size
        render( true )
      end

      def focused_panel
        @focusable_panels[ @focused_panel_index ]
      end

      def scroll_focused_panel( amount )
        panel = focused_panel
        @restore_findings_offset = nil
        @panel_scroll_offsets[ panel ] = [ @panel_scroll_offsets[ panel ].to_i + amount, 0 ].max
        render( true )
      end

      def navigate_focused_panel( amount )
        if focused_panel == :findings
          scroll_focused_panel(amount)
        else
          move_panel_row_selection(focused_panel, amount)
        end
      end

      def toggle_selected_composition
        toggle_selected_panel_row( :compositions )
        render( true )
      end

      def toggle_selected_package_or_assetmap
        toggle_selected_panel_row(:package_tree)
        render(true)
      end

      def move_panel_row_selection( panel_key, amount )
        actions = @panel_row_actions[ panel_key ]
        max_index = [ actions.size - 1, 0 ].max
        @panel_selected_rows[ panel_key ] = ( @panel_selected_rows[ panel_key ].to_i + amount ).clamp( 0, max_index )
        render( true )
      end

      def toggle_selected_panel_row( panel_key )
        action = @panel_row_actions[ panel_key ][ @panel_selected_rows[ panel_key ].to_i ]
        return unless action && action[:toggle]

        case action[ :toggle ]
        when :collapsible
          @expanded[panel_key][action[:key]] = !@expanded[panel_key][action[:key]]
        when :section
          @closed_sections[action[:key]] = !@closed_sections[action[:key]]
        when :assetmap
          am = action[ :subject ]
          @collapsed_assetmaps[ am.id ] = assetmap_open?( am ) ? true : false if am
        end
        @layout_priority = @focusable_panels.index(panel_key)
        @layout_size = nil
      end

      def remember_panel_row(panel, action)
        @panel_row_actions[panel] << action
      end

      # Text wraps differently after resizing and new checks can insert rows
      # above a selection. Retain the selected node and its continuation row.
      def tree_lines(panel, visible_size)
        previous = @panel_row_actions[panel]
        row = @panel_selected_rows[panel]
        selected = previous[row]
        @panel_row_actions[panel] = []
        @panel_cursor_rows.delete(panel)
        lines = yield
        actions = @panel_row_actions[panel]
        if selected && actions[row] != selected && (first = actions.index(selected))
          continuation = row - previous.index(selected)
          row = first
          row += 1 while continuation > row - first && actions[row + 1] == selected
        end
        row = @panel_selected_rows[panel] = row.clamp(0, [lines.size - 1, 0].max)
        focused = focused_panel == panel
        lines[row] = focus_line(lines[row]) if focused && lines[row]
        ensure_panel_cursor_visible(panel, focused ? row : @panel_cursor_rows[panel], visible_size, lines.size)
        lines
      end

      def render( force = false )
        return unless @active

        @render_mutex.synchronize do
          now = Time.now
          return if ! force && now - @last_render_at < @render_interval

          # Save the dimensions actually drawn. A resize mid-render must
          # still be noticed on the next poll, even after inspection ends.
          size = console_size
          frame = build_frame(size)
          frame = quit_confirmation_frame(frame) if @confirm_quit
          if @last_frame.empty? || @last_size != size
            STDOUT.write "\033[2J\033[H"
            STDOUT.write frame.join( "\r\n" )
          else
            frame.each_with_index do |line, idx|
              next if @last_frame[ idx ] == line

              STDOUT.write "\033[#{ idx + 1 };1H#{ line }\033[K"
            end
          end
          STDOUT.flush
          @last_frame = frame
          @last_size = size
          @last_render_at = Time.now
        end
      end

      def quit_confirmation_frame(frame)
        width = safe_frame_width
        box_width = [width, 58].min
        message = 'Quit ongoing inspection?'
        choices = 'y: quit and save partial log | n/Enter/Esc: continue'
        if frame.size < 5 || box_width < 8
          rows = [fit_line('Quit? y/n', width)]
        else
          content = wrap_finding(message, box_width - 2) + wrap_finding(choices, box_width - 2)
          rows = panel('Confirm quit', content, box_width, [content.size + 2, frame.size].min)
        end
        top = [ (frame.size - rows.size) / 2, 0 ].max
        left = ' ' * [(width - box_width) / 2, 0].max
        result = frame.dup
        rows.each_with_index { |row, index| result[top + index] = fit_line(left + row, width) }
        result
      end

      def exit_label
        return colorize('RUNNING', :accent) if @exit_code.nil?

        @exit_code == DCP_OK ? colorize('OK', :ok) : colorize("EXIT #{@exit_code}", :error)
      end

      def header_lines(width)
        elapsed = duration_label((@finished_at || Time.now) - @started_at)
        right = "#{exit_label}  #{elapsed}"
        left = "#{APP_NAME} #{APP_VERSION}"
        ["asdcplib #{@asdcplib_version || '…'}", RUBY_VERSION_PLATFORM,
         @started_at.strftime('started %Y-%m-%d %H:%M:%S')].each do |item|
          break if display_width(left + item + right) + 4 > width

          left += "  #{item}"
        end
        gap = ' ' * [width - display_width(left + right), 1].max
        [colorize(left, :title) + gap + right, scope_line(width), colorize(metric_line(width), :muted)]
      end

      def scope_line(width)
        return "#{@phase}  waiting for model" unless @run

        path = (@run.root_path || @root_path).to_s
        prefix = "#{@phase}  "
        available = width - display_width(prefix)
        path = '…' + take_display(path.reverse, available - 1).reverse if display_width(path) > available
        prefix + path
      end

      def metric_line(width = nil)
        return '' unless @run

        counts = hash_status_counts
        skipped = counts.sum { |key, count| key.start_with?('skipped', 'unchecked') ? count : 0 }
        failed = counts.values_at('mismatch', 'empty', 'missing').sum
        groups = [
          "errors #{diagnostic_count(:error)}  hints #{diagnostic_count(:hint)}",
          "CPL #{@run.compositions.size}",
          "hash OK #{counts['OK'].to_i}  skipped #{skipped}  fail #{failed}",
          "PKL #{@run.packing_lists.size}", "assets #{@run.assets.size}",
          "AM #{@run.assetmaps.size}", "packages #{@run.packages.size}",
          "siginfo #{diagnostic_count(:siginfo)}", package_total_size_label
        ]
        line = +''
        groups.compact.each do |item|
          next if width && display_width(line + item) + 2 > width

          line << '  ' unless line.empty?
          line << item
        end
        line
      end

      def now_panel( width )
        current = @current_hash_asset
        lines = []
        if current
          path = compact_path(current.assetmap_path || current.packing_list_path || current.absolute_path)
          lines << "#{colorize("Hashing #{short_id(current.id)}", :accent)}  #{path}"
          lines << hash_context(current)
          lines << hash_progress_line( current, [ width - 2, 1 ].max )
        else
          lines << colorize( @activity, :accent )
          if @current_subject && @current_subject.respond_to?( :id )
            subject = @current_subject
            lines << if subject.is_a?(ReelAsset)
              "CPL #{short_id(subject.reel.composition.id)}  Reel #{subject.reel.number}  #{subject.kind} #{short_id(subject.id)}"
            else
              "#{subject.class.name.split('::').last} #{short_id(subject.id)}"
            end
          else
            lines << "Focus #{ @root_path || 'pending' }"
          end
          audio = @audio_progress
          lines << (audio ? audio_progress_tfs_line(width - 2, audio) : colorize(@progress || 'Waiting for next model update', :muted))
        end
        panel('Now', lines, width, NOW_HEIGHT)
      end

      def parse_hash_progress( text )
        return nil unless text =~ /(?<percent>\d{1,3})%\s+\[[^\]]*\]\s+ETA\s+(?<eta>\S+)\s+Elapsed\s+(?<elapsed>\S+)/

        {
          :percent => [ Regexp.last_match( :percent ).to_i, 100 ].min,
          :eta => Regexp.last_match( :eta ),
          :elapsed => Regexp.last_match( :elapsed )
        }
      end

      def hash_progress_line( asset, width )
        progress = @hash_progress || parse_hash_progress( @progress.to_s )
        return colorize( @progress || @activity, :muted ) unless progress

        percent = progress[ :percent ].to_i.clamp( 0, 100 )
        spinner = hash_spinner
        amount = hash_progress_amount( asset, percent )
        suffix_parts = [ "#{ percent.to_s.rjust( 3 ) }%", amount, "eta #{ progress[ :eta ] }", "elapsed #{ progress[ :elapsed ] }" ].compact
        prefix = "#{ colorize( spinner, :accent ) } "
        suffix = suffix_parts.join( '  ' )
        bar_width = [ 20, width - display_width( prefix ) - display_width( suffix ) - 2 ].min

        if bar_width < 8
          compact_suffix = [ "#{ percent }%", amount ].compact.join( '  ' )
          return fit_line( "#{ prefix }#{ colorize( compact_suffix, :muted ) }", width ).rstrip
        end

        "#{ prefix }#{ progress_bar( percent, bar_width ) } #{ colorize( suffix, :muted ) }"
      end

      def parse_audio_progress( text )
        return nil unless text =~ /(?<label>.+): Audio analysis: (?<percent>\d{1,3})%\s+(?<current>\S+)\/(?<total>\S+)/

        {
          :label => Regexp.last_match( :label ),
          :percent => [ Regexp.last_match( :percent ).to_i, 100 ].min,
          :current => Regexp.last_match( :current ),
          :total => Regexp.last_match( :total )
        }
      end

      def audio_progress_tfs_line(width, audio)
        percent = audio[ :percent ].to_i.clamp( 0, 100 )
        prefix = "#{ colorize( hash_spinner, :accent ) } "
        suffix = "#{ percent.to_s.rjust( 3 ) }%  #{ audio[ :current ] }/#{ audio[ :total ] }"
        return "#{suffix}  #{audio[:label]}" if width < display_width(prefix + suffix) + 35

        label_width = [ width - display_width( prefix ) - 20 - display_width( suffix ) - 4, 12 ].max
        label = take_display( audio[ :label ], label_width )
        "#{ prefix }#{ colorize( label, :accent ) } #{ progress_bar( percent, 20 ) } #{ colorize( suffix, :muted ) }"
      end

      def hash_spinner
        frames = %w( ⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏ )
        frames[ ( Time.now.to_f * 12 ).to_i % frames.size ]
      end

      def hash_progress_amount( asset, percent )
        total = asset.size_actual || asset.size_listed
        return nil unless total && total.to_i > 0

        done = ( total.to_i * percent / 100.0 ).round
        "#{ size_label( done ) }/#{ size_label( total ) }"
      end

      def progress_bar( percent, width )
        filled = ( width * percent / 100.0 ).floor
        filled = [ filled, width ].min
        if percent >= 100
          return colorize( '━' * width, :ok )
        end

        head = filled < width ? colorize( '╸', :accent ) : ''
        complete = colorize( '━' * filled, :accent )
        remaining = colorize( '─' * [ width - filled - ( head.empty? ? 0 : 1 ), 0 ].max, :muted )
        "#{ complete }#{ head }#{ remaining }"
      end

      def structure_lines( max_body_height = nil, width = nil )
        return [ 'Waiting for inspection run' ] unless @run
        return [ @finished_at ? 'No packages found' : 'No packages discovered yet' ] if @run.packages.empty?

        tree_lines(:package_tree, max_body_height) do
          lines = []
          @run.packages.each do |pkg|
            remember_panel_row(:package_tree, toggle: :collapsible, key: pkg.base_path, subject: pkg)
            open = @expanded[:package_tree][pkg.base_path]
            current = current_package?(pkg)
            @panel_cursor_rows[:package_tree] = lines.size if current
            path = compact_path(pkg.base_path)
            lines << "#{current ? '▶' : ' '} #{open ? '▾' : '▸'} #{path.empty? ? '.' : path}  #{pkg.assetmaps.size} AM"
            next unless open

            pkg.assetmaps.each do |am|
              remember_panel_row(:package_tree, toggle: :assetmap, subject: am)
              open_am = assetmap_open?(am)
              current = current_package_tree_subject?(am)
              @panel_cursor_rows[:package_tree] = lines.size if current
              lines << "  ├#{current ? '▶' : '─'} #{open_am ? '▾' : '▸'} AM  #{status_token(am)} #{short_id(am.id)}  #{compact_path(am.path)}  #{am.assets.size} asset#{plural_suffix(am.assets.size)}"
              lines.concat assetmap_asset_lines(am, width || 100, lines.size) if open_am
            end
          end
          lines
        end
      end

      def composition_lines(max_body_height = nil, width = nil)
        return ['Waiting for compositions'] unless @run
        return [@finished_at ? 'No compositions found' : 'No compositions detected yet'] if @run.compositions.empty?

        tree_lines(:compositions, max_body_height) do
          lines = []
          @run.compositions.values.each do |cpl|
            remember_panel_row(:compositions, toggle: :collapsible, key: cpl.id, subject: cpl)
            current = current_composition?(cpl)
            @panel_cursor_rows[:compositions] = lines.size if current
            open = @expanded[:compositions][cpl.id]
            lines << "#{current ? '▶' : ' '} #{open ? '▾' : '▸'} #{composition_summary_text(cpl)}"
            lines.concat composition_details(cpl, width || 100) if open
          end
          lines
        end
      end

      def current_package_tree_asset
        return @current_hash_asset if @current_hash_asset
        return @current_subject if @current_subject.is_a?( DcpAsset )
        return @current_subject.asset if @current_subject.is_a?( ReelAsset ) && @current_subject.asset
        return @run.assets[ @current_subject.id ] if @run && @current_subject.respond_to?( :id ) && @run.assets[ @current_subject.id ]

        nil
      end

      def current_assetmap
        return current_package_tree_asset.assetmap if current_package_tree_asset && current_package_tree_asset.assetmap
        return @current_subject if @current_subject.is_a?( AssetMap )
        return @current_subject.assetmap if @current_subject.is_a?( PackingList ) && @current_subject.assetmap
        return @current_subject.packing_lists.first.assetmap if @current_subject.is_a?( CompositionPlaylist ) && @current_subject.packing_lists.first
        return @current_subject.asset.assetmap if @current_subject.is_a?( ReelAsset ) && @current_subject.asset && @current_subject.asset.assetmap

        nil
      end

      def current_package?( pkg )
        current_am = current_assetmap
        return true if current_am && pkg.assetmaps.include?( current_am )

        false
      end

      def current_composition_ids
        return [] unless @current_subject || @current_hash_asset

        case @current_subject
        when CompositionPlaylist
          [ @current_subject.id ]
        when ReelAsset
          [ @current_subject.reel.composition.id ]
        when PackingList
          @current_subject.compositions.map { |cpl| cpl.id }
        else
          asset = current_package_tree_asset
          ids = asset ? asset.reel_references.map { |ref| ref.reel.composition.id } : []
          ids << asset.id if asset && @run && @run.compositions[ asset.id ]
          ids.uniq
        end
      end

      def current_reel_asset_ids
        return [ @current_subject.id ] if @current_subject.is_a?( ReelAsset )

        asset = current_package_tree_asset
        asset ? [ asset.id ] : []
      end

      def current_package_tree_subject?( subject )
        return false unless subject
        return true if subject == @current_subject || subject == @current_hash_asset
        return true if subject.respond_to?( :id ) && @current_subject.respond_to?( :id ) && subject.id == @current_subject.id
        return true if current_package_tree_asset && subject.respond_to?( :id ) && subject.id == current_package_tree_asset.id

        false
      end

      def current_composition?( cpl )
        current_composition_ids.include?( cpl.id )
      end

      def current_reel_asset?( reel_asset )
        return reel_asset.equal?(@current_subject) if @current_subject.is_a?(ReelAsset)
        current_reel_asset_ids.include?( reel_asset.id ) ||
          ( @current_hash_asset && reel_asset.asset == @current_hash_asset ) ||
          ( @current_subject.is_a?( ReelAsset ) && reel_asset == @current_subject )
      end

      def assetmap_open?( am )
        return ! @collapsed_assetmaps[ am.id ] if @collapsed_assetmaps.key?( am.id )

        true
      end

      def assetmap_asset_lines( am, width, base_row = 0 )
        lines = []
        # Exclude the rows already displayed in the PKL/CPL subtree.
        listed = am.packing_lists.flat_map { |pkl| [pkl.id, *pkl.compositions.map(&:id)] }.to_set
        remaining_assets = am.assets.reject { |asset| listed.include?(asset.id) }
        remaining_assets.sort_by! { |asset| [asset_role_label(asset), asset.assetmap_path.to_s, asset.id.to_s] }

        pkls = am.packing_lists
        pkls.each_with_index do |pkl, index|
          connector = index == pkls.size - 1 && remaining_assets.empty? ? '└' : '├'
          pkl_asset = @run.assets[ pkl.id ]
          left = "  │  #{ connector }─ PKL #{ status_token( pkl ) } #{ short_id( pkl.id ) }  #{ compact_path( pkl.path ) }"
          remember_panel_row( :package_tree, :subject => pkl )
          @panel_cursor_rows[ :package_tree ] = base_row + lines.size if current_package_tree_subject?( pkl ) || current_package_tree_subject?( pkl_asset )
          lines << package_tree_row( left, nil, width )
          pkl.compositions.each_with_index do |cpl, cpl_index|
            cpl_asset = @run.assets[ cpl.id ]
            cpl_connector = cpl_index == pkl.compositions.size - 1 ? '└' : '├'
            title = cpl.title || cpl.annotation || compact_path( cpl.path )
            left = "  │  │  #{ cpl_connector }─ CPL #{ status_token( cpl ) } #{ short_id( cpl.id ) }  #{ title }"
            remember_panel_row( :package_tree, :subject => cpl )
            @panel_cursor_rows[ :package_tree ] = base_row + lines.size if current_package_tree_subject?( cpl ) || current_package_tree_subject?( cpl_asset )
            lines << package_tree_row( left, cpl_asset, width )
          end
        end

        remaining_assets.each_with_index do |asset, index|
          connector = index == remaining_assets.size - 1 ? '└' : '├'
          remember_panel_row( :package_tree, :subject => asset )
          @panel_cursor_rows[ :package_tree ] = base_row + lines.size if current_package_tree_subject?( asset )
          # A subtitle PKL can have thousands of PNGs. Only format rows
          # that will be displayed in this frame.
          lines << lambda do
            path = compact_path(asset.assetmap_path || asset.packing_list_path || asset.absolute_path)
            package_tree_row("  │  #{connector}─ #{asset_role_label(asset)} #{short_id(asset.id)}  #{path}", asset, width)
          end
        end

        lines
      end

      def package_tree_row( left, asset, width )
        if asset && current_package_tree_subject?( asset )
          marked = left.sub( /([├└])─ / ) { "#{ Regexp.last_match( 1 ) }#{ colorize( '▶', :accent ) } " }
          left = marked == left ? "#{ colorize( '▶', :accent ) } #{ left }" : marked
        end
        return left unless asset

        fields = [hash_state_label(asset)]
        fields << size_label(asset.size_actual || asset.size_listed).rjust(9) if width >= 55
        fields << take_display(type_label(asset.type), 18).ljust(18) if width >= 78
        right = fields.join('  ')
        join_left_right( left, right, width )
      end

      def join_left_right( left, right, width )
        available_left = width - display_width( right ) - 2
        if available_left > 8
          left = fit_line( left, available_left ).rstrip
          "#{ left }#{ ' ' * [ width - display_width( left ) - display_width( right ), 1 ].max }#{ right }"
        else
          "#{ left }  #{ right }"
        end
      end

      def hash_state_label( asset )
        state = asset_state( asset )
        role = case state
        when 'OK' then :ok
        when 'checking' then :accent
        when /\Askipped/, 'known' then :muted
        when /\Aunchecked/ then :warn
        else :error
        end
        state = 'unchecked' if state.start_with?('unchecked')
        state = 'missing hash' if asset.hash_status == 'missing' && asset.present != false
        state = 'skipped (--np)' if state == 'skipped PNG (--np)'
        colorize( take_display( state, 15 ).rjust( 15 ), role )
      end

      def asset_role_label( asset )
        type = type_label( asset.type )
        return 'CPL' if type == 'xml' && @run.compositions[ asset.id ]
        return 'PKL' if type == 'xml' && @run.packing_lists[ asset.id ]
        return 'MXF' if type == 'mxf'

        'Asset'
      end

      def focus_line(line)
        line = line.call if line.respond_to?(:call)
        marked = line.sub(/\A[ ▶]/, '●')
        colorize(marked, :reverse)
      end

      def sync_findings_selection
        return if focused_panel == :findings

        action = @panel_row_actions[focused_panel][@panel_selected_rows[focused_panel].to_i]
        subject = action && action[:subject]
        return if subject.equal?(@findings_subject)

        @finding_context = nil
        @findings_subject = subject
        @restore_findings_offset = nil
        @panel_scroll_offsets[:findings] = 0
      end

      def finding_subjects(subject)
        children = case subject
        when Model::DcpPackage then subject.assetmaps
        when Model::AssetMap then subject.packing_lists + subject.assets
        when Model::PackingList then subject.compositions + subject.assets
        when Model::CompositionPlaylist then subject.reels
        when Model::Reel then subject.assets
        when Model::ReelAsset then [subject.asset].compact
        else []
        end
        [subject, *children.flat_map { |child| finding_subjects(child) }].compact.uniq
      end

      def finding_context
        return unless @findings_subject

        return @finding_context if @finding_context && @finding_context[:selection].equal?(@findings_subject)

        subjects = finding_subjects(@findings_subject)
        tokens = subjects.flat_map do |subject|
          [:id, :absolute_path].filter_map do |field|
            value = subject.public_send(field) if subject.respond_to?(field)
            value.to_s unless value.nil? || value.to_s.empty?
          end
        end.uniq
        matcher = tokens.empty? ? nil : /(?<![[:alnum:]_-])(?:#{Regexp.union(tokens)})(?![[:alnum:]_-])/
        reels = case @findings_subject
        when Model::Reel then [@findings_subject]
        when Model::ReelAsset then [@findings_subject.reel]
        when Model::DcpAsset then @findings_subject.reel_references.map(&:reel).uniq
        else []
        end
        @finding_context = { selection: @findings_subject, subjects: subjects, matcher: matcher, reels: reels }
      end

      def related_finding?(context, text, subject = nil)
        # A specific reel reference takes precedence over a shared MXF ID.
        if (match = /\bCPL\s+([^:\s]+):\s*Reel\s+(\d+)\b:?\s*(\w+)?/i.match(text.to_s))
          cpl_id, reel_no, kind = match.captures
          selected = @findings_subject
          case selected
          when Model::CompositionPlaylist
            return selected.id == cpl_id
          when Model::Reel, Model::ReelAsset, Model::DcpAsset
            return context[:reels].any? do |reel|
              next false unless reel.composition.id == cpl_id && reel.number.to_i == reel_no.to_i
              next true if selected.is_a?(Model::Reel)
              explicit = reel.assets.select { |asset| asset.kind == kind }
              # Timed-text messages use "DCSubtitle <id>" or "SMPTE timed
              # text <id>" in place of the CPL element name.
              if (id = text[/\b(?:DCSubtitle|SMPTE timed text)\s+([^:\s]+):/, 1])
                next id == selected.id
              end
              explicit.empty? || explicit.any? { |asset| asset.id == selected.id }
            end
          end
        end
        return true if subject && context[:subjects].include?(subject)
        return true if context[:matcher]&.match?(text.to_s)

        # Many legacy diagnostics identify a reel by CPL UUID and reel number
        # rather than by the UUID of its media asset.
        context[:reels].any? do |reel|
          text.to_s.include?(reel.composition.id) &&
            text.to_s.match?(/\bReel\s+0*#{Regexp.escape(reel.number.to_s)}\b/i)
        end
      end

      def finding_selection_label
        subject = @findings_subject
        case subject
        when Model::DcpPackage then "Package #{compact_path(subject.base_path)}"
        when Model::Reel then "CPL #{short_id(subject.composition.id)} / Reel #{subject.number}"
        when Model::ReelAsset then "CPL #{short_id(subject.reel.composition.id)} / Reel #{subject.reel.number} / #{subject.kind} #{short_id(subject.id)}"
        else "#{subject.class.name.split('::').last} #{short_id(subject.id)}"
        end
      end

      # The run is append-only. Extend the index in the renderer so redraws
      # and cursor motion need not rescan all successful asset checks.
      def index_events
        while @events_seen < @run.events.size
          event = @run.events[@events_seen]
          @events_seen += 1
          if event.kind == :check
            @failed_checks << event if event.data[:status] == :error
            if event.data[:status] == :info || (event.data[:status] == :ok && %i[jpeg2000 iab subtitles].include?(event.data[:kind]))
              @info_checks << event
            end
            @skipped_checks += 1 if event.data[:status] == :skipped
          elsif !event.data[:hash_status]
            @finding_context = nil
          end
        end
      end

      def selection_path
        subject = @findings_subject
        subject = subject.asset if subject.is_a?(Model::ReelAsset)
        return File.expand_path(subject.base_path, @root_path) if subject.is_a?(Model::DcpPackage)
        return unless subject.respond_to?(:absolute_path)

        subject.absolute_path
      end

      def information_entries
        scope = @finished_at ? [metric_line] : []
        scope << "Inspected #{@run.root_path || @root_path}" if @finished_at && @summary.none? { |line| line.start_with?('Inspected ') }
        entries = (scope + @result_paths + (@summary - run_note_lines)).map { |text| { level: :info, text: text } }
        known = entries.to_h { |entry| [entry[:text], true] }
        @info_checks.each do |event|
          text = clean_text(event.data[:message]).strip
          next if text.empty? || known.key?(text)

          if event.subject.is_a?(CompositionPlaylist) && !text.start_with?('CPL ')
            text = "CPL #{event.subject.id}: #{text}"
          end
          entries << { level: :info, text: text, subject: event.subject }
        end
        entries
      end

      def findings_lines(width = nil)
        return ['Waiting for checks'] unless @run

        sync_findings_selection
        index_events
        show_info = %i[all info].include?(@filter)
        entries = diagnostic_entries.select { |entry| @filter == :all || entry[:level] == @filter }
        if %i[all error].include?(@filter)
          reported = entries.to_h { |entry| [entry[:text], true] }
          @failed_checks.reverse_each do |event|
            message = clean_text(event.data[:message]).strip
            next if reported.key?(message)
            next if event.data[:kind] == :composition && message.start_with?('Composition validation failed: ')

            entries << { level: :error, text: message, subject: event.subject, event: event }
          end
        end
        entries.concat(information_entries) if show_info
        lines = [findings_status_line]
        if @findings_subject
          context = finding_context unless entries.empty?
          related, entries = entries.partition { |entry| related_finding?(context, entry[:text], entry[:subject]) }
          lines << colorize("Related to #{finding_selection_label}", :title)
          lines.concat related.map { |entry| diagnostic_line(entry) }
          lines << 'No findings recorded for this selection' if related.empty?
          path = selection_path if show_info
          lines << colorize("Path  #{path}", :muted) if path
          lines << ''
          lines << colorize('Other findings', :title)
        end
        if show_info
          notes = run_note_lines
          lines << run_note_summary(notes) if notes.any?
          lines << colorize("#{@skipped_checks} skipped check#{plural_suffix(@skipped_checks)}", :warn) if @skipped_checks.positive?
        end
        lines.concat entries.map { |entry| diagnostic_line(entry) }
        width ? lines.flat_map { |line| wrap_finding(line, width) } : lines
      end

      # Wrap complete messages before panel scrolling, including unbroken paths.
      def wrap_finding(line, width)
        if @finding_wrap_width != width
          @finding_wrap_width = width
          @finding_wrap_cache = {}
        end
        @finding_wrap_cache[line] ||= wrap_text(line, width)
      end

      def wrap_text(line, width)
        plain = clean_text(line).gsub(/\e\[[0-9;]*m/, '')
        color = line[/\e\[[0-9;]*m/] || ''
        rows = [+'']
        used = 0
        plain.each_char do |char|
          size = char_width(char)
          if used + size > width && !rows.last.empty?
            rows << +''
            used = 0
          end
          rows[-1] << char
          used += size
        end
        rows.map { |row| color.empty? ? row : "#{color}#{row}\e[0m" }
      end

      def run_note_lines
        @summary.select do |line|
          line =~ /\A(?:Hash checks skipped|Schema checks skipped|Audio analysis skipped|PNG asset hash checks skipped|J2K header inspection skipped)/
        end
      end

      def findings_title
        @filter == :all ? 'Findings' : "Findings [#{@filter}]"
      end

      def findings_status_line
        errors = diagnostic_count( :error )
        hints = diagnostic_count( :hint )
        siginfo = diagnostic_count( :siginfo )
        role = errors > 0 ? :error : ( hints > 0 ? :warn : :ok )
        colorize( "#{ errors } error#{ plural_suffix( errors ) }  #{ hints } hint#{ plural_suffix( hints ) }  #{ siginfo } siginfo", role )
      end

      def run_note_summary( notes )
        compact = notes.map do |note|
          case note
          when /\AHash checks skipped for assets bigger than (.+)\z/
            "hash limit #{ Regexp.last_match( 1 ) }"
          when /\AHash checks skipped for (.+)\z/
            "hash skipped #{ Regexp.last_match( 1 ) }"
          when /\AAudio analysis skipped\z/
            'audio skipped'
          when /\ASchema checks skipped\z/
            'schema skipped'
          else
            note
          end
        end
        colorize( "Run notes  #{ compact.join( '  |  ' ) }", :muted )
      end

      def check_event_line( event )
        subject = event.subject.respond_to?( :id ) ? short_id( event.subject.id ) : event.subject.class.name
        status = event.data[ :status ].to_s.upcase
        role = case event.data[ :status ]
        when :ok then :ok
        when :skipped then :warn
        else :error
        end
        "#{ colorize( status.rjust( 7 ), role ) }  #{ event.data[ :kind ] }  #{ subject }  #{ event.data[ :message ] }"
      end

      def diagnostic_line( entry )
        return check_event_line(entry[:event]) if entry[:event]
        role = case entry[ :level ]
        when :error then :error
        when :hint then :warn
        else :info
        end
        "#{ colorize( entry[ :level ].to_s.upcase.rjust( 7 ), role ) }  #{ entry[ :text ] }"
      end

      def package_total_size_label
        return nil unless @run

        sizes = @run.packing_lists.values.each_with_object( [ 0, 0 ] ) do |pkl, sums|
          next unless pkl.package_size_actual || pkl.package_size_listed

          sums[ 0 ] += pkl.package_size_actual.to_i
          sums[ 1 ] += pkl.package_size_listed.to_i
        end
        return nil if sizes[ 0 ] == 0 && sizes[ 1 ] == 0

        sizes[ 0 ] == sizes[ 1 ] ? size_label( sizes[ 0 ] ) : "#{ size_label( sizes[ 0 ] ) } listed #{ size_label( sizes[ 1 ] ) }"
      end

      def panel( title, content, width, height, focus_key = nil )
        return [] if height <= 0
        return fit_lines( content, width, height ) if width < 4 || height < 3

        inner = width - 2
        focused = focus_key && focused_panel == focus_key
        border_role = focused ? :accent : :border
        available = height - 2
        content = Array( content )
        if [:package_tree, :compositions].include?(focus_key)
          row = focused ? @panel_selected_rows[focus_key] : @panel_cursor_rows[focus_key]
          ensure_panel_cursor_visible(focus_key, row, available, content.size)
        end
        scroll = panel_scroll_offset( focus_key, content.size, available )
        scroll_text = content.size > available ? " #{scroll + 1}–#{scroll + available}/#{content.size} " : ''
        title_text = focused ? " ● #{ title }#{ scroll_text }" : " #{ title }#{scroll_text} "
        title_text = take_display( title_text, inner )
        top = "╭#{ title_text }#{ '─' * [ inner - display_width( title_text ), 0 ].max }╮"
        bottom = "╰#{ '─' * inner }╯"
        body = fit_lines( content, inner, available, scroll ).map { |line| "#{ colorize( '│', border_role ) }#{ line }#{ colorize( '│', border_role ) }" }
        body << "#{ colorize( '│', border_role ) }#{ fit_line( '', inner ) }#{ colorize( '│', border_role ) }" while body.size < available
        [ colorize( top, border_role ), *body, colorize( bottom, border_role ) ]
      end

      def panel_scroll_offset( focus_key, content_size, visible_size )
        return 0 unless focus_key

        max_offset = [ content_size - visible_size, 0 ].max
        @panel_scroll_offsets[ focus_key ] = @panel_scroll_offsets[ focus_key ].to_i.clamp( 0, max_offset )
      end

      def ensure_panel_cursor_visible( panel_key, row, visible_size, content_size = nil, padding = 5 )
        return unless panel_key && row

        visible_size = visible_size.to_i
        offset = @panel_scroll_offsets[ panel_key ].to_i
        return if visible_size <= 0

        row = row.to_i
        top_padding = [ padding - 1, 0 ].max
        bottom_padding = [ padding, 0 ].max
        if visible_size <= top_padding + bottom_padding + 1
          top_padding = bottom_padding = [ ( visible_size - 1 ) / 2, 0 ].max
        end

        if row < offset + top_padding
          offset = row - top_padding
        elsif row >= offset + visible_size - bottom_padding
          offset = row - visible_size + bottom_padding + 1
        end

        max_offset = content_size ? [ content_size.to_i - visible_size, 0 ].max : nil
        offset = [ offset, 0 ].max
        offset = [ offset, max_offset ].min if max_offset
        @panel_scroll_offsets[ panel_key ] = offset
      end

      def fit_lines(lines, width, max_lines, offset = 0)
        return [] if max_lines <= 0

        offset = offset.to_i.clamp(0, [lines.size - max_lines, 0].max)
        lines.slice(offset, max_lines).map do |line|
          fit_line(line.respond_to?(:call) ? line.call : line, width)
        end
      end

      def fit_line( line, width )
        line = clean_text( line )
        if display_width( line ) > width
          line = width > 1 ? take_display( line, width - 1 ) + '…' : take_display( line, width )
        end
        line + ( ' ' * [ width - display_width( line ), 0 ].max )
      end

      def take_display( line, width )
        output = +''
        consumed = 0
        line.to_s.scan( /#{ ANSI_RE }|./m ).each do |token|
          if token =~ ANSI_RE
            output << token
            next
          end
          token_width = char_width( token )
          break if consumed + token_width > width

          output << token
          consumed += token_width
        end
        output << RESET if @color_enabled && output.include?( "\033[" ) && ! output.end_with?( RESET )
        output
      end

      def clean_text( text )
        text.to_s.gsub( /\r/, '' )
                 .gsub( /\e\][^\a]*(?:\a|\e\\)/, '' )
                 .gsub( /\uFE0F/, '' )
                 .gsub( /OK\s*✅/, 'OK' )
                 .gsub( '✅', '[OK]' )
                 .gsub( '❌', '[ERR]' )
                 .gsub( /\n/, ' ' )
                 .gsub( /\t/, ' ' )
      end

      def display_width( line )
        strip_ansi( line ).each_char.sum { |char| char_width( char ) }
      end

      def strip_ansi( line )
        line.to_s.gsub( ANSI_RE, '' )
      end

      def char_width( char )
        codepoint = char.ord
        return 0 if codepoint < 32
        return 2 if ( codepoint >= 0x1100 && codepoint <= 0x115f ) ||
                    codepoint == 0x2329 ||
                    codepoint == 0x232a ||
                    ( codepoint >= 0x2e80 && codepoint <= 0xa4cf && codepoint != 0x303f ) ||
                    ( codepoint >= 0xac00 && codepoint <= 0xd7a3 ) ||
                    ( codepoint >= 0xf900 && codepoint <= 0xfaff ) ||
                    ( codepoint >= 0xfe10 && codepoint <= 0xfe19 ) ||
                    ( codepoint >= 0xfe30 && codepoint <= 0xfe6f ) ||
                    ( codepoint >= 0xff00 && codepoint <= 0xff60 ) ||
                    ( codepoint >= 0xffe0 && codepoint <= 0xffe6 )

        1
      end

      def console_size
        IO.console ? IO.console.winsize : [ 24, 100 ]
      rescue
        [ 24, 100 ]
      end

      def check_phase( kind )
        case kind
        when :hash then 'Hash checks'
        when :signature then 'Signatures'
        when :schema then 'Schema checks'
        else 'Checks'
        end
      end

      def activity_phase( text )
        case text
        when /Searching AssetMaps|Found .*Assetmap/i then 'Discovery'
        when /PKL|PackingList/i then 'PackingList'
        when /CPL|Composition/i then 'Composition'
        when /hash/i then 'Hash checks'
        when /Signature/i then 'Signatures'
        else nil
        end
      end

      def clear_current_hash_asset( subject )
        return unless @current_hash_asset && subject == @current_hash_asset
        return if subject.respond_to?( :hash_status ) && subject.hash_status == 'checking'

        @current_hash_asset = nil
        @progress = nil
        @hash_progress = nil
      end

      def hash_status_counts
        return Hash.new( 0 ) unless @run

        @run.assets.values.each_with_object( Hash.new( 0 ) ) do |asset, counts|
          counts[ asset.hash_status ] += 1 if asset.respond_to?( :hash_status ) && asset.hash_status
        end
      end

      def diagnostic_count( level )
        return @inspection_findings.fetch( level, [] ).size if @inspection_findings

        @diagnostics.count { |entry| entry[ :level ] == level }
      end

      def diagnostic_entries
        return @diagnostics unless @inspection_findings

        @inspection_findings.flat_map do |level, messages|
          messages.each_with_index.map do |message, index|
            entry = { :level => level, :text => clean_text( message ).strip }
            subject = @findings_collector&.subject_for(level, index)
            entry[:subject] = subject if subject
            entry
          end
        end
      end

      def hash_context(asset)
        package = compact_path(asset.assetmap&.package&.base_path || @root_path)
        pkls = asset.packing_lists.map { |pkl| short_id(pkl.id) }
        refs = asset.reel_references.map { |ref| "CPL #{short_id(ref.reel.composition.id)} R#{ref.reel.number} #{ref.kind}" }
        ["AM #{asset.assetmap ? short_id(asset.assetmap.id) : 'unknown'}",
         "PKL #{pkls.empty? ? 'unknown' : pkls.join(', ')}",
         refs.empty? ? 'No known CPL reel reference' : refs.join('  '),
         "DCP #{package.empty? ? '.' : package}"].join('  ')
      end

      def status_token( node )
        checks = node.respond_to?( :checks ) ? node.checks : []
        return colorize( 'ERR', :error ) if checks.any? { |check| check.status == :error }
        if node.is_a?(Model::CompositionPlaylist)
          assets = node.reels.flat_map(&:assets).map(&:asset).compact
          return colorize('ERR', :error) if assets.any? { |asset| asset.present == false || asset.checks.any? { |check| check.status == :error } }
          return colorize('ERR', :error) if node.completeness_status == :incomplete
          return colorize('EXT', :warn) if node.completeness_status == :external
          return colorize('WRN', :warn) if node.completeness_status == :warning
          return colorize(@finished_at ? 'N/A' : '···', :muted) if node.completeness_status == :pending
        end
        return colorize( 'OK ', :ok ) if checks.any? { |check| check.status == :ok }

        colorize(@finished_at ? 'N/A' : '···', :muted)
      end

      def signature_schema_label( node )
        [ node.schema_status ? "schema #{ node.schema_status }" : nil, node.signature_status ].compact.join( '  ' )
      end

      def asset_state( asset )
        return 'missing' if asset.present == false
        return asset.hash_status if asset.hash_status

        'known'
      end

      def aligned_duration(frames, edit_rate)
        Inspection::Timing.format_units(frames, edit_rate).rjust(11)
      end

      def type_label( type )
        return 'unknown' if type.nil? || type.to_s.empty?

        label = type.to_s.split( /[\/#]/ ).last
        label.empty? ? type.to_s : label
      end

      def size_label( bytes )
        return (@finished_at ? '—' : 'pending') unless bytes

        bytes.respond_to?( :to_k ) ? bytes.to_k : bytes.to_s
      end

      def compact_path( path )
        return '' unless path

        path = path.to_s
        root = @root_path || ( @run && @run.root_path )
        if root && path.start_with?( root.to_s )
          path.sub( /^#{ Regexp.escape( root.to_s ) }\/?/, '' )
        else
          path
        end
      end

      def short_id( id )
        id = id.to_s
        id.size > 13 ? id[ 0, 8 ] : id
      end

      def plural_suffix( count )
        count == 1 ? '' : 's'
      end

      def duration_label( seconds )
        format_duration_short(seconds.to_i)
      end
    end


    class TFSLogger < DLogger
      def initialize( prefix, options, dashboard, io = $stdout )
        super( prefix, options, io )
        @dashboard = dashboard
      end

      def dev( text ) activity_out( text, @dev ) end
      def info( text ) activity_out( text, @info ) end
      def debug( text ) activity_out( text, @debug ) end
      def cpl( text ) activity_out( text, @cpl ) end

      def errors( text )
        diagnostic_out( :error, text, @errors )
      end

      def hints( text )
        diagnostic_out( :hint, text, @hints )
      end

      def siginfo( text )
        diagnostic_out( :siginfo, text, @siginfo )
      end

      def cr( text )
        @dashboard.progress( text ) if @dashboard
      end

      def outbound( text )
        @dashboard.activity( text ) if @dashboard
        append_full_log( text )
      end

      def outbound_colored( text, color )
        outbound( text )
      end

      def to_console( text )
        outbound( text )
      end

      def carriage_return( text )
        cr( text )
      end

      private

      def activity_out( text, loggable )
        @dashboard.activity( text ) if @dashboard
        append_full_log( text ) if loggable
      end

      def diagnostic_out( level, text, loggable )
        @dashboard.diagnostic( level, text ) if @dashboard
        append_full_log( text ) if loggable
      end

      def append_full_log( text )
        @full_log << text if @full_log
      end
    end


  end
end
