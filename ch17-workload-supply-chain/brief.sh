#!/bin/bash
# PodSecurity 거절·경고 메시지에서 괄호 안의 설명을 빼고 위반 항목 이름만 남긴다
sed -E 's/ \((pod or container|container|volume)[^)]*\)//g'
