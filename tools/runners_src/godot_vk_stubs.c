// SPDX-License-Identifier: MIT
// Godot 4.6.3 iOS Metal-only build: unused Vulkan driver symbols return VK_ERROR_INCOMPATIBLE_DRIVER (-9).
#include <stdint.h>
#include <stddef.h>

int32_t vkAllocateCommandBuffers(void) { return -9; /* VK_ERROR_INCOMPATIBLE_DRIVER */ }
int32_t vkAllocateDescriptorSets(void) { return -9; /* VK_ERROR_INCOMPATIBLE_DRIVER */ }
int32_t vkAllocateMemory(void) { return -9; /* VK_ERROR_INCOMPATIBLE_DRIVER */ }
int32_t vkBeginCommandBuffer(void) { return -9; /* VK_ERROR_INCOMPATIBLE_DRIVER */ }
int32_t vkBindBufferMemory(void) { return -9; /* VK_ERROR_INCOMPATIBLE_DRIVER */ }
int32_t vkBindBufferMemory2(void) { return -9; /* VK_ERROR_INCOMPATIBLE_DRIVER */ }
int32_t vkBindImageMemory(void) { return -9; /* VK_ERROR_INCOMPATIBLE_DRIVER */ }
int32_t vkBindImageMemory2(void) { return -9; /* VK_ERROR_INCOMPATIBLE_DRIVER */ }
void vkCmdBeginRenderPass(void) {}
void vkCmdBindDescriptorSets(void) {}
void vkCmdBindIndexBuffer(void) {}
void vkCmdBindPipeline(void) {}
void vkCmdBindVertexBuffers(void) {}
void vkCmdClearAttachments(void) {}
void vkCmdClearColorImage(void) {}
void vkCmdClearDepthStencilImage(void) {}
void vkCmdCopyBuffer(void) {}
void vkCmdCopyBufferToImage(void) {}
void vkCmdCopyImage(void) {}
void vkCmdCopyImageToBuffer(void) {}
void vkCmdDispatch(void) {}
void vkCmdDispatchIndirect(void) {}
void vkCmdDraw(void) {}
void vkCmdDrawIndexed(void) {}
void vkCmdDrawIndexedIndirect(void) {}
void vkCmdDrawIndexedIndirectCount(void) {}
void vkCmdDrawIndirect(void) {}
void vkCmdDrawIndirectCount(void) {}
void vkCmdEndRenderPass(void) {}
void vkCmdExecuteCommands(void) {}
void vkCmdFillBuffer(void) {}
void vkCmdNextSubpass(void) {}
void vkCmdPipelineBarrier(void) {}
void vkCmdPushConstants(void) {}
void vkCmdResetQueryPool(void) {}
void vkCmdResolveImage(void) {}
void vkCmdSetBlendConstants(void) {}
void vkCmdSetLineWidth(void) {}
void vkCmdSetScissor(void) {}
void vkCmdSetViewport(void) {}
void vkCmdWriteTimestamp(void) {}
int32_t vkCreateBuffer(void) { return -9; /* VK_ERROR_INCOMPATIBLE_DRIVER */ }
int32_t vkCreateBufferView(void) { return -9; /* VK_ERROR_INCOMPATIBLE_DRIVER */ }
int32_t vkCreateCommandPool(void) { return -9; /* VK_ERROR_INCOMPATIBLE_DRIVER */ }
int32_t vkCreateComputePipelines(void) { return -9; /* VK_ERROR_INCOMPATIBLE_DRIVER */ }
int32_t vkCreateDescriptorPool(void) { return -9; /* VK_ERROR_INCOMPATIBLE_DRIVER */ }
int32_t vkCreateDescriptorSetLayout(void) { return -9; /* VK_ERROR_INCOMPATIBLE_DRIVER */ }
int32_t vkCreateDevice(void) { return -9; /* VK_ERROR_INCOMPATIBLE_DRIVER */ }
int32_t vkCreateFence(void) { return -9; /* VK_ERROR_INCOMPATIBLE_DRIVER */ }
int32_t vkCreateFramebuffer(void) { return -9; /* VK_ERROR_INCOMPATIBLE_DRIVER */ }
int32_t vkCreateGraphicsPipelines(void) { return -9; /* VK_ERROR_INCOMPATIBLE_DRIVER */ }
int32_t vkCreateImage(void) { return -9; /* VK_ERROR_INCOMPATIBLE_DRIVER */ }
int32_t vkCreateImageView(void) { return -9; /* VK_ERROR_INCOMPATIBLE_DRIVER */ }
int32_t vkCreateInstance(void) { return -9; /* VK_ERROR_INCOMPATIBLE_DRIVER */ }
int32_t vkCreateMetalSurfaceEXT(void) { return -9; /* VK_ERROR_INCOMPATIBLE_DRIVER */ }
int32_t vkCreatePipelineCache(void) { return -9; /* VK_ERROR_INCOMPATIBLE_DRIVER */ }
int32_t vkCreatePipelineLayout(void) { return -9; /* VK_ERROR_INCOMPATIBLE_DRIVER */ }
int32_t vkCreateQueryPool(void) { return -9; /* VK_ERROR_INCOMPATIBLE_DRIVER */ }
int32_t vkCreateRenderPass(void) { return -9; /* VK_ERROR_INCOMPATIBLE_DRIVER */ }
int32_t vkCreateSampler(void) { return -9; /* VK_ERROR_INCOMPATIBLE_DRIVER */ }
int32_t vkCreateSemaphore(void) { return -9; /* VK_ERROR_INCOMPATIBLE_DRIVER */ }
int32_t vkCreateShaderModule(void) { return -9; /* VK_ERROR_INCOMPATIBLE_DRIVER */ }
void vkDestroyBuffer(void) {}
void vkDestroyBufferView(void) {}
void vkDestroyCommandPool(void) {}
void vkDestroyDescriptorPool(void) {}
void vkDestroyDescriptorSetLayout(void) {}
void vkDestroyDevice(void) {}
void vkDestroyFence(void) {}
void vkDestroyFramebuffer(void) {}
void vkDestroyImage(void) {}
void vkDestroyImageView(void) {}
void vkDestroyInstance(void) {}
void vkDestroyPipeline(void) {}
void vkDestroyPipelineCache(void) {}
void vkDestroyPipelineLayout(void) {}
void vkDestroyQueryPool(void) {}
void vkDestroyRenderPass(void) {}
void vkDestroySampler(void) {}
void vkDestroySemaphore(void) {}
void vkDestroyShaderModule(void) {}
void vkDestroySurfaceKHR(void) {}
int32_t vkEndCommandBuffer(void) { return -9; /* VK_ERROR_INCOMPATIBLE_DRIVER */ }
int32_t vkEnumerateDeviceExtensionProperties(void) { return -9; /* VK_ERROR_INCOMPATIBLE_DRIVER */ }
int32_t vkEnumerateInstanceExtensionProperties(void) { return -9; /* VK_ERROR_INCOMPATIBLE_DRIVER */ }
int32_t vkEnumerateInstanceLayerProperties(void) { return -9; /* VK_ERROR_INCOMPATIBLE_DRIVER */ }
int32_t vkEnumeratePhysicalDevices(void) { return -9; /* VK_ERROR_INCOMPATIBLE_DRIVER */ }
int32_t vkFlushMappedMemoryRanges(void) { return -9; /* VK_ERROR_INCOMPATIBLE_DRIVER */ }
void vkFreeDescriptorSets(void) {}
void vkFreeMemory(void) {}
void vkGetBufferDeviceAddress(void) {}
void vkGetBufferMemoryRequirements(void) {}
void vkGetBufferMemoryRequirements2(void) {}
void *vkGetDeviceProcAddr(void *a, const char *b) { (void)a; (void)b; return NULL; }
void vkGetDeviceQueue(void) {}
void vkGetFenceStatus(void) {}
void vkGetImageMemoryRequirements(void) {}
void vkGetImageMemoryRequirements2(void) {}
void vkGetImageSubresourceLayout(void) {}
void *vkGetInstanceProcAddr(void *a, const char *b) { (void)a; (void)b; return NULL; }
void vkGetPhysicalDeviceFeatures(void) {}
void vkGetPhysicalDeviceFormatProperties(void) {}
void vkGetPhysicalDeviceMemoryProperties(void) {}
void vkGetPhysicalDeviceMemoryProperties2(void) {}
void vkGetPhysicalDeviceProperties(void) {}
void vkGetPhysicalDeviceQueueFamilyProperties(void) {}
void vkGetPhysicalDeviceSurfaceSupportKHR(void) {}
void vkGetPipelineCacheData(void) {}
void vkGetQueryPoolResults(void) {}
int32_t vkInvalidateMappedMemoryRanges(void) { return -9; /* VK_ERROR_INCOMPATIBLE_DRIVER */ }
int32_t vkMapMemory(void) { return -9; /* VK_ERROR_INCOMPATIBLE_DRIVER */ }
int32_t vkQueueSubmit(void) { return -9; /* VK_ERROR_INCOMPATIBLE_DRIVER */ }
void vkResetCommandPool(void) {}
void vkResetDescriptorPool(void) {}
void vkResetFences(void) {}
void vkUnmapMemory(void) {}
void vkUpdateDescriptorSets(void) {}
int32_t vkWaitForFences(void) { return -9; /* VK_ERROR_INCOMPATIBLE_DRIVER */ }
