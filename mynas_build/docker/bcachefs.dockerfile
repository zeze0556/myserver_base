FROM debian:13

MAINTAINER "--==RIX==--" <zeze0556.duckdns.org@gmail.com>

ENV TZ=Asia/Shanghai
ENV DEBIAN_FRONTEND=noninteractive

ADD ./install.sh /install.sh

RUN /install.sh

ADD ./start.sh /start.sh

#EXPOSE 22
