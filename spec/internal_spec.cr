require "./spec_helper"

describe WGPU::Internal do
  it "is the single implementation behind the public WGPU helpers" do
    str = "delegation"
    WGPU.view_to_s(WGPU.string_view(str)).should eq(WGPU::Internal.view_to_s(WGPU::Internal.string_view(str)))
    WGPU.null_string_view.length.should eq(WGPU::Internal.null_string_view.length)
    WGPU.empty_string_view.length.should eq(0)
    WGPU.null(LibWGPU::Buffer).null?.should be_true

    # Backward-compatible aliases point at the very same objects.
    WGPU::PENDING_TIMEOUT_RESULTS.should be(WGPU::Internal::PENDING_TIMEOUT_RESULTS)
    WGPU::PENDING_TIMEOUT_MUTEX.should be(WGPU::Internal::PENDING_TIMEOUT_MUTEX)
  end

  it "classifies surface texture statuses that skip a frame (incl. Occluded)" do
    WGPU::Internal.skip_surface_frame?(LibWGPU::SurfaceGetCurrentTextureStatus::Timeout).should be_true
    WGPU::Internal.skip_surface_frame?(LibWGPU::SurfaceGetCurrentTextureStatus::Outdated).should be_true
    WGPU::Internal.skip_surface_frame?(LibWGPU::SurfaceGetCurrentTextureStatus::Lost).should be_true
    WGPU::Internal.skip_surface_frame?(LibWGPU::SurfaceGetCurrentTextureStatus::Occluded).should be_true
    WGPU::Internal.skip_surface_frame?(LibWGPU::SurfaceGetCurrentTextureStatus::SuccessOptimal).should be_false
    WGPU::Internal.skip_surface_frame?(LibWGPU::SurfaceGetCurrentTextureStatus::SuccessSuboptimal).should be_false
    WGPU::Internal.skip_surface_frame?(LibWGPU::SurfaceGetCurrentTextureStatus::Error).should be_false
  end

  it "builds label views (bytes for a String, empty for nil)" do
    label = "my label"
    WGPU::Internal.view_to_s(WGPU::Internal.label_view(label)).should eq("my label")

    empty = WGPU::Internal.label_view(nil)
    empty.data.null?.should be_true
    empty.length.should eq(0)
  end

  it "returns as soon as the condition holds" do
    WGPU.create_instance do |instance|
      calls = 0
      WGPU::Internal.wait_until(instance) { (calls += 1) >= 3 }
      calls.should eq(3)
    end
  end

  it "raises WGPU::Error on timeout and retains the pending result box" do
    WGPU.create_instance do |instance|
      box = Pointer(UInt8).malloc(1).as(Void*)
      expect_raises(WGPU::Error, /timed out/) do
        WGPU::Internal.wait_until(instance, box, 10.milliseconds) { false }
      end
      WGPU::Internal::PENDING_TIMEOUT_RESULTS.should contain(box)

      # A null keep_alive is never retained.
      size = WGPU::Internal::PENDING_TIMEOUT_RESULTS.size
      expect_raises(WGPU::Error) do
        WGPU::Internal.wait_until(instance, timeout: 10.milliseconds) { false }
      end
      WGPU::Internal::PENDING_TIMEOUT_RESULTS.size.should eq(size)
    end
  end

  it "tells the callback to release a handle that arrives after the timeout" do
    WGPU.create_instance do |instance|
      adapter = WGPU.request_adapter(instance)
      message = WGPU.empty_string_view
      success = LibWGPU::RequestAdapterStatus::Success

      result = WGPU::Internal::RequestResult(LibWGPU::Adapter, LibWGPU::RequestAdapterStatus).new
      result.complete(adapter, success, message).should be_true
      result.wait(instance, 10.milliseconds)
      result.handle.should eq adapter

      late = WGPU::Internal::RequestResult(LibWGPU::Adapter, LibWGPU::RequestAdapterStatus).new
      expect_raises(WGPU::Error, /timed out/) { late.wait(instance, 10.milliseconds) }
      late.complete(adapter, success, message).should be_false
      late.handle.should be_nil
      LibWGPU.adapter_release(adapter)
    end
  end
end
