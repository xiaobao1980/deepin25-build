本目录放 build-rkmpp.yml (ARM runner) 产出的预编硬解栈 deb: rkmpp-stack_<ver>_arm64.deb (+.sha256)。
主脚本 step 9 检测到本目录有包时先安装再复核, 复核不过自动回落源码编译。RKMPP_DEB=no 强制编译。
