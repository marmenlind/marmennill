{% unless flag?(:win32) %}
  lib LibC
    fun setpgid(pid : PidT, pgid : PidT) : Int
    fun getpgid(pid : PidT) : PidT
    fun dup(oldfd : Int) : Int
    fun nice(inc : Int) : Int
    {% if flag?(:linux) %}
      PR_SET_PDEATHSIG = 1
      PR_SET_CHILD_SUBREAPER = 36
      fun prctl(option : Int, ...) : Int
    {% end %}
  end
{% else %}
  lib LibC
    JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE = 0x00002000_u32
    BELOW_NORMAL_PRIORITY_CLASS        = 0x00004000_u32
    fun TerminateJobObject(job : HANDLE, code : UInt) : BOOL
    fun SetStdHandle(which : DWORD, handle : HANDLE) : BOOL
    fun SetPriorityClass(hProcess : HANDLE, dwPriorityClass : DWORD) : BOOL
  end

  class Process
    # Crystal's Win32 spawn returns CREATE_SUSPENDED process information.
    # Crystal::System::Process.new resumes the thread and closes hThread.
    def initialize(*, worker_job : LibC::HANDLE, args : Array(String), env : Env)
      begin
        input = stdio_to_fd(Redirect::Pipe, for: STDIN)
        output = stdio_to_fd(Redirect::Pipe, for: STDOUT)
        error = stdio_to_fd(Redirect::Pipe, for: STDERR)
        info = Crystal::System::Process.spawn(Crystal::System::Process.prepare_args(args),
          false, env, false, input, output, error, nil) do |code, command|
          raise IO::Error.from_os_error("Cannot launch #{command}", code)
        end
        begin
          if LibC.AssignProcessToJobObject(worker_job, info.hProcess) == 0
            raise IO::Error.from_winerror("AssignProcessToJobObject")
          end
          LibC.SetPriorityClass(info.hProcess, LibC::BELOW_NORMAL_PRIORITY_CLASS)
          state = Crystal::System::Process.new(info)
        rescue ex
          LibC.TerminateProcess(info.hProcess, 1)
          LibC.CloseHandle(info.hProcess)
          LibC.CloseHandle(info.hThread)
          raise ex
        end
      rescue ex
        close
        raise ex
      ensure
        input.try &.close
        output.try &.close
        error.try &.close
      end
      @process_info = state
    end
  end
{% end %}

module Marmennill::ProcessTree
  def self.enter_worker_process_group : Int64
    {% if flag?(:win32) %}
      Process.pid
    {% else %}
      {% if flag?(:linux) %}
        raise IO::Error.from_errno("prctl") if LibC.prctl(LibC::PR_SET_PDEATHSIG, Signal::KILL.value, 0, 0, 0) == -1
        # The parent could have died between spawn and arming PDEATHSIG.
        if (ppid_str = ENV["MARMENNILL_PARENT_PID"]?) && (expected_ppid = ppid_str.to_i64?) && LibC.getppid.to_i64 != expected_ppid
          LibC._exit(1)
        end
      {% else %}
        if expected_ppid = ENV["MARMENNILL_PARENT_PID"]?.try(&.to_i64?)
          # A compiler pass may monopolize the worker's main fiber.
          Analysis.run_background do
            loop do
              parent = Process.ppid
              LibC._exit(1) if parent == 1 || parent != expected_ppid
              sleep 250.milliseconds
            end
          end
        end
      {% end %}
      failed = LibC.setpgid(0, 0) == -1
      raise IO::Error.from_errno("setpgid") if failed && Errno.value != Errno::EPERM
      pgid = LibC.getpgid(0).to_i64
      raise "Worker is not group leader" unless pgid == Process.pid
      STDERR.puts "Already group leader #{pgid}" if failed
      {% if flag?(:linux) %}
        # Adopt orphaned macro subprocesses even in containers without a
        # reaping PID 1. A fiber trap can be starved by compiler CPU work.
        # Only async-signal-safe calls here. The parent's KILL deadline
        # bounds waitpid even when a descendant ignores TERM.
        raise IO::Error.from_errno("prctl") if LibC.prctl(LibC::PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0) == -1
        action = LibC::Sigaction.new
        action.sa_flags = LibC::SA_SIGINFO
        action.sa_sigaction = ->(_sig : Int32, _info : LibC::SiginfoT*, _context : Void*) do
          while LibC.waitpid(-1, out _, 0) > 0 || Errno.value == Errno::EINTR
          end
          LibC._exit(1)
        end
        raise IO::Error.from_errno("sigaction") if LibC.sigaction(LibC::SIGTERM, pointerof(action), nil) == -1
      {% end %}
      LibC.nice(10)
      failed ? Process.pid : pgid
    {% end %}
  end

  {% if flag?(:win32) %}
    def self.spawn_worker_in_job(args, env)
      job = LibC.CreateJobObjectW(nil, nil)
      raise IO::Error.from_winerror("CreateJobObjectW") if job.null?
      begin
        limits = LibC::JOBOBJECT_EXTENDED_LIMIT_INFORMATION.new
        limits.basicLimitInformation.limitFlags = LibC::JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
        if LibC.SetInformationJobObject(job, LibC::JOBOBJECTINFOCLASS::ExtendedLimitInformation,
             pointerof(limits), sizeof(typeof(limits))) == 0
          raise IO::Error.from_winerror("SetInformationJobObject")
        end
        Handle.new(Process.new(worker_job: job, args: args, env: env), job)
      rescue ex
        LibC.CloseHandle(job)
        raise ex
      end
    end
  {% end %}

  class Handle
    getter process : Process
    @pgid : Int64?
    @reaped = Atomic(Bool).new(false)

    {% if flag?(:win32) %}
      def initialize(@process, @job : LibC::HANDLE)
      end

      private def close_job
        unless @job.null?
          LibC.CloseHandle(@job)
          @job = LibC::HANDLE.null
        end
      end
    {% else %}
      def initialize(@process)
      end
    {% end %}

    def set_verified_pgid(pgid : Int64)
      raise ArgumentError.new("Invalid worker group") unless pgid > 0 && pgid == @process.pid
      {% unless flag?(:win32) %}
        raise "Worker group mismatch" unless LibC.getpgid(pgid.to_i32) == pgid
      {% end %}
      @pgid = pgid
    end

    def terminate_tree(grace : Time::Span = 200.milliseconds) : Nil
      return if @reaped.get
      {% if flag?(:win32) %}
        unless @job.null?
          LibC.TerminateJobObject(@job, 1)
          close_job
        end
      {% else %}
        if pgid = @pgid
          LibC.kill(-pgid.to_i32, Signal::TERM.value)
          deadline = Time.instant + grace
          until @process.terminated? || Time.instant >= deadline
            sleep 5.milliseconds
          end
          LibC.kill(-pgid.to_i32, Signal::KILL.value)
        end
        begin
          @process.terminate(graceful: false)
        rescue ex
          raise ex unless @process.terminated?
        end
      {% end %}
    end

    # Only after the owner has drained or closed all pipes.
    def reap : Process::Status?
      return if @reaped.swap(true)
      begin
        @process.wait
      ensure
        {% if flag?(:win32) %}
          close_job
        {% end %}
      end
    end
  end
end
