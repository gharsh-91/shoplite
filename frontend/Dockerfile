FROM node:22-alpine AS build
WORKDIR /app
COPY package*.json ./
RUN  npm install
COPY . .
RUN npm run build

FROM nginx:stable-alpine
COPY --from=build /app/dist /var/www/shoplite
COPY nginx/shoplite.conf /etc/nginx/conf.d/default.conf
RUN sed -i 's/BACKEND_PRIVATE_IP/backend/' /etc/nginx/conf.d/default.conf
EXPOSE 80