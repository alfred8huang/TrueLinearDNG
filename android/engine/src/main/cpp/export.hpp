// SPDX-License-Identifier: MIT
#pragma once
#include "pipeline.hpp"
#include <cstdio>

namespace tl {
enum class Format { Heic10, Png16, Jpeg };
class Output {
    FILE* file=nullptr;
    std::string path;
public:
    explicit Output(const std::string& destination);
    Output(const Output&)=delete;
    Output& operator=(const Output&)=delete;
    ~Output();
    FILE* handle() const {return file;}
    void write(const void* data,size_t n);
    long tell() const;
    void seek(long offset);
    void commit();
};
void writeHeic(Output&,const Pipeline&,int workers,const Progress&);
void exportFile(const Source&,const Look&,const Settings&,const std::string& path,Format,
                const Progress& progress = {});
} // namespace tl
