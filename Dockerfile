# Lightweight web server image to host the pre-built React app
FROM nginx:alpine

# Replace the default server config with one listening on port 3000
# and falling back to index.html for client-side routes
RUN rm /etc/nginx/conf.d/default.conf
COPY nginx.conf /etc/nginx/conf.d/default.conf

# Copy the static production build
COPY dist /usr/share/nginx/html

EXPOSE 3000

CMD ["nginx", "-g", "daemon off;"]
